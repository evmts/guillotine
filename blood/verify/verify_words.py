#!/usr/bin/env python3
"""Prove compiled 256-bit Blood word functions against EVM semantics with Z3.

The input is normalized LLVM IR text. Each function must be one straight-line
block that reads 32-byte inputs and writes a 32-byte result. Anything else is
rejected. Scalar instructions and solver calls come from verify_ir.py. See
WORDS.md for the assumptions.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

import verify_ir as v

LIMBS = (0, 8, 16, 24)  # Byte offsets, least significant limb first.
REQUIRED = {"noalias", "align 8", "dereferenceable(32)"}
PARAM = re.compile(
    r"ptr((?: (?:noalias|nonnull|noundef|readonly|align 8|captures\(none\)|dereferenceable\(32\)"
    rf"|sret\(%{v.NAME}\)))*) %({v.NAME})"
)
HEADER = re.compile(
    rf"define ((?:\w+ )*)(void|i1) @{v.NAME}\((.*)\)"
    r"((?: (?:local_unnamed_addr|unnamed_addr|align \d+|#\d+))*) \{"
)
HEADER_WORDS = {"internal", "private", "hidden", "dso_local", "fastcc", "ccc", "noundef", "zeroext"}
FUNCTION_ATTRS = {
    "inlinehint", "alwaysinline", "noinline", "nounwind", "mustprogress", "nofree", "nosync", "norecurse", "willreturn",
}  # fmt: skip


@dataclasses.dataclass(frozen=True)
class Spec:
    """`result` is an SMT term over the 256-bit constants `a` and `b`."""

    inputs: int
    width: int
    result: str


SPECS = {
    "word_add": Spec(2, 256, "(bvadd a b)"),
    "word_sub": Spec(2, 256, "(bvsub a b)"),
    "word_lt": Spec(2, 1, "(ite (bvult a b) #b1 #b0)"),
    "word_and": Spec(2, 256, "(bvand a b)"),
    "word_or": Spec(2, 256, "(bvor a b)"),
    "word_xor": Spec(2, 256, "(bvxor a b)"),
    "word_not": Spec(1, 256, "(bvnot a)"),
    "word_is_zero": Spec(1, 1, "(ite (= a (_ bv0 256)) #b1 #b0)"),
    "word_is_negative": Spec(1, 1, "(ite (bvslt a (_ bv0 256)) #b1 #b0)"),
}


@dataclasses.dataclass
class Words:
    module: v.Module
    structs: set[str]  # Types laid out as four i64 limbs.


@dataclasses.dataclass
class Result:
    symbol: str
    proved: bool
    reasons: list[str]
    counterexample: dict[str, str] | None


def load(text: str) -> Words:
    structs = re.findall(rf"^%({v.NAME}) = type \{{ i64, i64, i64, i64 \}}$", text, re.M)
    return Words(v.Module(text), set(structs))


def resolve(words: Words, op: str) -> str:
    pattern = re.compile(rf"blood\$guillotine_guillotine\.{op}\$[0-9a-f]{{32}}")
    found = [name for name in words.module.raw if pattern.fullmatch(name)]
    if len(found) != 1:
        raise v.Reject(f"expected one symbol for {op}, found {len(found)}")
    return found[0]


def signature(words: Words, header: str, spec: Spec) -> dict[str, tuple[str, int]]:
    """Checks the header. Returns each pointer parameter as (region, offset)."""
    match = HEADER.fullmatch(header)
    if not match or set(match.group(1).split()) - HEADER_WORDS:
        raise v.Reject(f"unsupported header: {header}")
    writes = spec.width == 256
    if match.group(2) != ("void" if writes else "i1"):
        raise v.Reject(f"unexpected return type: {header}")

    for group in re.findall(r"#(\d+)", match.group(4)):
        if group not in words.module.groups:
            raise v.Reject(f"unknown attribute group #{group}")
        attrs = re.sub(r'"[^"]*"(?:="[^"]*")?', "", words.module.groups[group])
        if not writes:
            attrs = attrs.replace("memory(argmem: read)", "")
        if unknown := set(attrs.split()) - FUNCTION_ATTRS:
            raise v.Reject(f"unsupported function attribute: {' '.join(sorted(unknown))}")

    params = match.group(3).split(", ")
    regions = ["out"] * writes + ["a", "b"][: spec.inputs]
    if len(params) != len(regions):
        raise v.Reject(f"expected {len(regions)} parameters, found {len(params)}")
    pointers: dict[str, tuple[str, int]] = {}
    for region, param in zip(regions, params):
        parts = PARAM.fullmatch(param)
        if not parts:
            raise v.Reject(f"unsupported parameter: {param}")
        attrs, name = parts.groups()
        # The memory model needs these facts, so the IR must state them.
        for attr in sorted(REQUIRED):
            if f" {attr}" not in attrs:
                raise v.Reject(f"parameter {name} lacks {attr}")
        struct = re.findall(rf"sret\(%({v.NAME})\)", attrs)
        if len(struct) != (region == "out") or (struct and "readonly" in attrs):
            raise v.Reject(f"unsupported parameter: {param}")
        if struct and struct[0] not in words.structs:
            raise v.Reject(f"%{struct[0]} is not a 4 x i64 struct")
        if name in pointers:
            raise v.Reject(f"%{name} is assigned twice")
        pointers[name] = (region, 0)
    return pointers


class Block:
    """Runs one straight-line block over disjoint 32-byte regions."""

    def __init__(self, words: Words, pointers: dict[str, tuple[str, int]]):
        self.encoder = v.Encoder(words.module)
        self.env: dict = {}
        self.pointers = pointers
        self.cells: dict[tuple[str, int], v.Value] = {}
        for region in sorted({region for region, _ in pointers.values()} - {"out"}):
            for offset in LIMBS:
                term = self.encoder.bits(64, f"((_ extract {8 * offset + 63} {8 * offset}) {region})")
                self.cells[region, offset] = (64, term, "false")

    def pointer(self, name: str) -> tuple[str, int]:
        if name not in self.pointers:
            raise v.Reject(f"{name} is not a tracked pointer")
        return self.pointers[name]

    def access(self, name: str, align: str, line: str) -> tuple[str, int]:
        region, offset = self.pointer(name)
        if offset not in LIMBS:
            raise v.Reject(f"access is outside the limbs of {region}: {line}")
        if int(align) not in (1, 2, 4, 8):
            raise v.Reject(f"unproved alignment: {line}")
        return region, offset

    def step(self, line: str) -> None:
        if match := re.fullmatch(rf"store i64 {v.OPERAND}, ptr ([%@]{v.NAME}), align (\d+)", line):
            region, offset = self.access(match.group(2).removeprefix("%"), match.group(3), line)
            if region != "out":
                raise v.Reject(f"stores to input {region}: {line}")
            self.cells[region, offset] = self.encoder.value(self.env, match.group(1), 64)
            return

        target = re.match(rf"%({v.NAME}) = ", line)
        if target and (target.group(1) in self.env or target.group(1) in self.pointers):
            raise v.Reject(f"%{target.group(1)} is assigned twice")
        rhs = line[target.end() :] if target else ""

        gep = rf"getelementptr(?: (?:inbounds|nuw|nusw))* i8, ptr ([%@]{v.NAME}), i64 (-?\d+)"
        if match := re.fullmatch(gep, rhs):
            region, offset = self.pointer(match.group(1).removeprefix("%"))
            index = int(match.group(2))
            # This makes `inbounds`, `nuw` and `nusw` true, so the result is not poison.
            if index < 0 or offset + index > 32:
                raise v.Reject(f"pointer leaves {region}: {line}")
            self.pointers[target.group(1)] = (region, offset + index)
            return
        if match := re.fullmatch(rf"load i64, ptr ([%@]{v.NAME}), align (\d+)", rhs):
            cell = self.access(match.group(1).removeprefix("%"), match.group(2), line)
            if cell not in self.cells:
                raise v.Reject(f"reads uninitialized memory: {line}")
            self.env[target.group(1)] = self.cells[cell]
            return

        if rhs.startswith(("phi ", "alloca ", "load ", "getelementptr ")) or line.startswith("store ") or re.search(r"\bcall\b[^@]*@(?!llvm\.)", line):
            raise v.Reject(f"unsupported instruction: {line}")
        try:
            self.encoder.instruction(line, self.env, {}, set())
        except v.Unmodelled as error:
            raise v.Reject(f"unsupported instruction: {line}") from error

    def result(self, line: str, spec: Spec) -> v.Value:
        if spec.width == 1:
            match = re.fullmatch(rf"ret i1 {v.OPERAND}", line)
            if not match:
                raise v.Reject(f"unsupported return: {line}")
            return self.encoder.value(self.env, match.group(1), 1)
        if line != "ret void":
            raise v.Reject(f"unsupported return: {line}")
        missing = [offset for offset in LIMBS if ("out", offset) not in self.cells]
        if missing:
            raise v.Reject(f"result bytes at {missing} are never written")
        limbs = [self.cells["out", offset] for offset in reversed(LIMBS)]
        term = f"(concat {' '.join(term for _, term, _ in limbs)})"
        return 256, self.encoder.bits(256, term), v.any_of([poison for _, _, poison in limbs])


def encode(words: Words, op: str) -> tuple[v.Encoder, str]:
    """Returns the encoding, with its failure conditions, and the result term."""
    spec = SPECS[op]
    header, body = words.module.raw[resolve(words, op)]
    block = Block(words, signature(words, header, spec))
    lines = [re.sub(v.METADATA, "", line) for line in body]
    if lines and re.fullmatch(rf"{v.NAME}:", lines[0]):
        lines = lines[1:]
    if not lines:
        raise v.Reject(f"{op} has no body")
    for line in lines[:-1]:
        block.step(line)
    _, term, poison = block.result(lines[-1], spec)
    block.encoder.fail_if("result is poison", poison)
    block.encoder.fail_if("result differs from the specification", f"(not (= {term} {spec.result}))")
    return block.encoder, term


def solve(encoder: v.Encoder, term: str, op: str, symbol: str, solver: v.Solver) -> Result:
    spec = SPECS[op]
    base = "\n".join(["(declare-const a (_ BitVec 256))", "(declare-const b (_ BitVec 256))", *encoder.lines])
    failures = [name for _, name in encoder.failures]
    query = f"{base}\n(assert {v.any_of(failures)})\n(check-sat)\n"
    if solver.run(query) == "sat":
        answer = solver.output(f"{query}(get-value (a b {' '.join(failures)}))\n")
        values = dict(re.findall(r"\(([ab]) #x([0-9a-f]{64})\)", answer))
        if values.keys() != {"a", "b"}:
            raise v.Reject(f"cannot read the counterexample: {answer[:400]}")
        true = set(re.findall(r"\((t\d+) true\)", answer))
        reasons = list(dict.fromkeys(reason for reason, name in encoder.failures if name in true))
        return Result(symbol, False, reasons, values)

    # The same encoding must refute a specification with one bit flipped.
    wrong = f"(not (= {term} (bvxor {spec.result} (_ bv1 {spec.width}))))"
    if solver.run(f"{base}\n(assert {wrong})\n(check-sat)\n") != "sat":
        raise v.Reject(f"{op}: the encoding also accepts a wrong specification")
    return Result(symbol, True, [], None)


def verify(words: Words, op: str, solver: v.Solver) -> Result:
    encoder, term = encode(words, op)
    return solve(encoder, term, op, resolve(words, op), solver)


def mutant(line: str) -> str | None:
    """Changes one instruction's operation, or moves one pointer to another limb."""
    swaps = {"add": "sub", "sub": "add", "and": "or", "or": "and", "xor": "or", "zext": "sext", "sext": "zext"}
    preds = {"eq": "ne", "ne": "eq", "ult": "uge", "uge": "ult", "ugt": "ule", "ule": "ugt", "slt": "sge", "sge": "slt"}
    calls = {"uadd": "usub", "usub": "uadd"}
    if match := re.search(r"= (add|sub|and|or|xor|zext|sext)(?: (?:nuw|nsw|nneg|disjoint))* i(?=\d)", line):
        return f"{line[: match.start()]}= {swaps[match.group(1)]} i{line[match.end() :]}"
    if match := re.search(r"= icmp (?:samesign )?(\w+) ", line):
        if match.group(1) in preds:
            return f"{line[: match.start()]}= icmp {preds[match.group(1)]} {line[match.end() :]}"
    if match := re.search(r"@llvm\.(uadd|usub)\.with", line):
        return f"{line[: match.start(1)]}{calls[match.group(1)]}{line[match.end(1) :]}"
    if match := re.search(r"(= getelementptr .*, i64 )(8|16|24)$", line):
        return f"{line[: match.start(2)]}{int(match.group(2)) ^ 8}"
    return None


def mutate(words: Words, op: str, solver: v.Solver) -> dict:
    """Mutates the real body one line at a time. A solver failure is an error, not a refutation."""
    symbol = resolve(words, op)
    body = words.module.raw[symbol][1]
    counts: dict = {"refuted": 0, "rejected": 0, "survived": []}
    for index, line in enumerate(body):
        changed = mutant(line)
        if changed is None:
            continue
        body[index] = changed
        try:
            encoded = encode(words, op)
        except v.Reject:
            counts["rejected"] += 1
            continue
        finally:
            body[index] = line
        if solve(*encoded, op, symbol, solver).proved:
            counts["survived"].append(f"{line} -> {changed}")
        else:
            counts["refuted"] += 1
    return counts


def check(words: Words, op: str, solver: v.Solver, mutants: bool) -> dict:
    """Proves one function and returns its report entry."""
    entry: dict = {"proved": False, "passed": False}
    try:
        result = verify(words, op, solver)
        entry.update(dataclasses.asdict(result), passed=result.proved)
        print(f"{'PROVED' if result.proved else 'REFUTED'} {op}")
        if not result.proved:
            print(f"  {'; '.join(result.reasons)} at {result.counterexample}")
        elif mutants:
            counts = entry["mutants"] = mutate(words, op, solver)
            entry["passed"] = counts["refuted"] > 0 and not counts["survived"]
            print(f"  mutants: {counts['refuted']} refuted, {counts['rejected']} rejected")
            for survivor in counts["survived"]:
                print(f"  survived: {survivor}")
    except v.Reject as error:
        entry.update(passed=False, error=str(error))
        print(f"FAIL {op}: {error}", file=sys.stderr)
    return entry


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ir", type=Path, help="normalized LLVM IR file")
    parser.add_argument("--report", type=Path, required=True, help="write a JSON report")
    parser.add_argument("--mutants", action="store_true", help="also require mutants of this IR to fail")
    parser.add_argument("--z3", default="z3", help="Z3 binary")
    parser.add_argument("--timeout", type=int, default=120, help="seconds per solver query")
    args = parser.parse_args(argv)

    solver = v.Solver(args.z3, args.timeout)
    report: dict = {"passed": False, "ir": str(args.ir), "functions": {}}
    try:
        data = args.ir.read_bytes()
        report["ir_sha256"] = hashlib.sha256(data).hexdigest()
        version = subprocess.run([args.z3, "--version"], check=True, capture_output=True, text=True)
        report["solver"] = version.stdout.strip()
        words = load(data.decode())
        for op in SPECS:
            report["functions"][op] = check(words, op, solver, args.mutants)
        report["passed"] = all(entry["passed"] for entry in report["functions"].values())
    except (v.Reject, OSError, UnicodeError, subprocess.CalledProcessError) as error:
        report["error"] = str(error)
        print(f"FAIL: {error}", file=sys.stderr)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
