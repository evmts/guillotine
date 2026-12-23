#!/usr/bin/env python3
"""Prove compiled Blood functions against EVM specifications with Z3.

`--build` builds the release library, captures the LLVM IR that Blood hands to
clang, normalizes it with LLVM `opt`, and proves the internal production
functions. `--production` proves them in IR that is already normalized. With
neither, the input must define the exported names itself, as the unit fixtures do.

The translator covers acyclic integer code and non-escaping stack slots. It
fails closed: code it does not model must be proved unreachable, and anything it
cannot parse is rejected. See README.md for the assumptions.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PASSES = "mem2reg,instcombine,simplifycfg"
HOMEBREW_OPT = "/opt/homebrew/opt/llvm@22/bin/opt"
MANGLED = r"blood\$guillotine_guillotine\.{name}\$[0-9a-f]{{32}}"
# Keeps a copy of every IR file that Blood compiles, then runs the real compiler.
WRAPPER = """#!/bin/sh
set -eu
for arg in "$@"; do
  case $arg in
    *.ll) cp "$arg" "$(mktemp {captured}/XXXXXXXX)" ;;
  esac
done
exec {cc} "$@"
"""

NAME = r'(?:"[^"]*"|[\w.$-]+)'
OPERAND = rf"(%{NAME}|-?\d+|true|false|undef|poison)"
LABEL = rf"label %({NAME})"
RANGE = r"range\(i\d+ -?\d+, -?\d+\)"
METADATA = r"(?:, !(?:dbg|prof|srcloc|unpredictable) !\d+)+$"
PLAIN_ATTRS = {"noundef", "zeroext", "signext"}
CONVENTIONS = {"ccc", "fastcc", "coldcc", "tailcc"}
LINKAGE = {"dso_local", "hidden", "protected", "internal", "private", "available_externally"}
PAIR = r"\{ i\d+, i\d+ \}"
MEMORY_WIDTHS = {8, 16, 32, 64}
FLAGS = {
    "add": {"nuw", "nsw"},
    "sub": {"nuw", "nsw"},
    "mul": {"nuw", "nsw"},
    "shl": {"nuw", "nsw"},
    "lshr": {"exact"},
    "ashr": {"exact"},
    "udiv": {"exact"},
    "urem": set(),
    "and": set(),
    "or": {"disjoint"},
    "xor": set(),
}
ICMP = {
    "ugt": "bvugt", "uge": "bvuge", "ult": "bvult", "ule": "bvule",
    "sgt": "bvsgt", "sge": "bvsge", "slt": "bvslt", "sle": "bvsle",
}  # fmt: skip


class Reject(Exception):
    """The input cannot be verified."""


class Unmodelled(Exception):
    """An instruction has no model, so the proof must show it never runs."""


@dataclasses.dataclass(frozen=True)
class Spec:
    """`result` is an SMT term over the 64-bit constant `arg`, 0 <= arg <= limit.

    It may also use the 128-bit constant `square`, which is `arg * arg`.
    `probes` are inputs to try on the concrete model before any proof.
    """

    limit: int
    result: str
    probes: tuple[int, ...] = ()


# Two unsigned 64-bit factors fit in 128 bits, so this product is exact.
EXACT_SQUARE = (
    "(define-fun square () (_ BitVec 128) (bvmul ((_ zero_extend 64) arg) ((_ zero_extend 64) arg)))"
)
# Any concrete run is also a run of this model, so its `unsat` carries over. Its `sat` does not.
ANY_SQUARE = "(declare-const square (_ BitVec 128))"

# Exported names, for IR that defines them directly.
# 64-bit arithmetic is exact here: 3 * 524288 + 524288 ** 2 < 2 ** 64.
# The word count uses 65 bits so that `arg + 31` cannot wrap.
SPECS = {
    "blood_memory_gas_cost": Spec(
        524288,
        "(bvadd (bvmul (_ bv3 64) arg) (bvudiv ((_ extract 63 0) square) (_ bv512 64)))",
    ),
    "blood_word_count": Spec(
        2**64 - 1,
        "((_ extract 63 0) (bvudiv (bvadd ((_ zero_extend 1) arg) (_ bv31 65)) (_ bv32 65)))",
    ),
}

# Internal functions in namespace `guillotine`, found by their mangled names.
# The gas range crosses the point where the cost saturates (97184015232 words).
# 128-bit arithmetic is exact for any `square`: 3 * 2 ** 64 + 2 ** 128 / 512 < 2 ** 128.
PRODUCTION = {
    "memory_gas_cost": Spec(
        2**37 - 1,
        "(let ((cost (bvadd (bvmul (_ bv3 128) ((_ zero_extend 64) arg)) (bvudiv square (_ bv512 128))))) "
        f"(ite (bvugt cost (_ bv{2**64 - 1} 128)) (_ bv{2**64 - 1} 64) ((_ extract 63 0) cost)))",
        # The last cost that fits, the first that saturates, and the first whose square reaches 2 ** 73.
        (524288, 2**32, 97184015231, 97184015232, 97184016000),
    ),
    "word_count": SPECS["blood_word_count"],
}

# Every function that a verifier in this directory proves from the captured IR.
# Those outside PRODUCTION may be absent here; their own verifiers then fail.
PROOF_TARGETS = (
    *PRODUCTION,
    "word_add", "word_sub", "word_lt", "word_and", "word_or", "word_xor", "word_not", "word_is_zero", "word_is_negative",
    "state_sstore_price", "vm_keccak_gas", "ctx_log_data_gas", "ctx_block_distance", "state_address",
    "call_deploy_gas", "call_gas_cap",
    "tx_refund_cap", "tx_data_floor",
)  # fmt: skip


@dataclasses.dataclass
class Function:
    convention: str
    ranges: list[str]
    result: str
    params: list[tuple[int, str]]
    entry: str
    blocks: dict[str, list[str]]


class Module:
    """Splits a module into functions and parses each one when it is needed."""

    def __init__(self, text: str):
        self.raw: dict[str, tuple[str, list[str]]] = {}
        self.parsed: dict[str, Function] = {}
        lines = [re.sub(r"\s*;.*$", "", line).strip() for line in text.splitlines()]
        joined = "\n".join(lines)
        self.groups = dict(re.findall(r"^attributes #(\d+) = \{(.*)\}$", joined, re.M))
        ranges = re.findall(r"^!(\d+) = !\{i(\d+) (-?\d+), i(\d+) (-?\d+)\}$", joined, re.M)
        self.ranges = {key: (int(a), int(low), int(b), int(high)) for key, a, low, b, high in ranges}
        self.little_endian = re.search(r'^target datalayout = "e[-"]', joined, re.M) is not None
        body: list[str] | None = None
        for line in lines:
            if line.startswith("define "):
                match = re.match(rf"define [^@]*@({NAME})\(", line)
                if body is not None or not match or not line.endswith("{"):
                    raise Reject(f"cannot parse header: {line}")
                name = match.group(1).strip('"')
                if name in self.raw:
                    raise Reject(f"@{name} is defined twice")
                body = []
                self.raw[name] = (line, body)
            elif line == "}" and body is not None:
                body = None
            elif body is not None and line and not line.startswith("#dbg_"):
                body.append(line)
        if body is not None:
            raise Reject("the module ends inside a function")

    def noreturn(self, text: str) -> bool:
        groups = " ".join(self.groups.get(group, "noreturn") for group in re.findall(r"#(\d+)", text))
        return "noreturn" in f"{text} {groups}"

    def function(self, name: str) -> Function:
        if name not in self.parsed:
            if name not in self.raw:
                raise Reject(f"@{name} is not defined in the module")
            self.parsed[name] = self.parse(*self.raw[name])
        return self.parsed[name]

    def parse(self, header: str, body: list[str]) -> Function:
        match = re.fullmatch(
            rf"define ((?:\w+ )*)((?:{RANGE} )?)((?:\w+ )*)(i\d+|{PAIR}) @{NAME}\(([^()]*)\)(.*)\{{", header
        )
        if not match:
            raise Reject(f"unsupported header: {header}")
        words = (match.group(1) + match.group(3)).split()
        if set(words) - PLAIN_ATTRS - CONVENTIONS - LINKAGE:
            raise Reject(f"unsupported header words: {header}")
        if self.noreturn(match.group(6)):
            raise Reject(f"noreturn function: {header}")

        params = []
        for index, param in enumerate(filter(None, match.group(5).split(", "))):
            parts = re.fullmatch(rf"i(\d+)((?: \w+)*)(?: %({NAME}))?", param)
            if not parts or set(parts.group(2).split()) - PLAIN_ATTRS:
                raise Reject(f"unsupported header parameter: {param}")
            params.append((int(parts.group(1)), parts.group(3) or str(index)))

        label = str(sum(name.isdigit() for _, name in params))
        entry, blocks = "", {}
        for line in body:
            marker = re.fullmatch(rf"({NAME}):", line)
            if marker:
                label = marker.group(1)
            if marker or not entry:
                if label in blocks:
                    raise Reject(f"block {label} is defined twice")
                blocks[label] = []
                entry = entry or label
            if marker:
                continue
            block = blocks[label]
            if block and block[-1].startswith("switch ") and "]" not in block[-1]:
                block[-1] += " " + line
            else:
                block.append(line)
        blocks = {name: [re.sub(METADATA, "", line) for line in lines] for name, lines in blocks.items()}
        convention = next((word for word in words if word in CONVENTIONS), "ccc")
        ranges = [match.group(2)] if match.group(2) else []
        return Function(convention, ranges, match.group(4), params, entry, blocks)


def const(value: int, width: int) -> str:
    return f"(_ bv{value % 2**width} {width})"


def any_of(terms: list[str]) -> str:
    return f"(or false {' '.join(terms)})"


def order(fn: Function) -> tuple[list[str], dict[str, set[str]]]:
    """Returns the blocks in topological order, and each block's predecessors."""
    succs = {name: re.findall(LABEL, " ".join(lines)) for name, lines in fn.blocks.items()}
    preds: dict[str, set[str]] = {name: set() for name in fn.blocks}
    for name, targets in succs.items():
        for target in targets:
            if target not in preds:
                raise Reject(f"branch to missing block {target}")
            preds[target].add(name)
    done: list[str] = []
    active: set[str] = set()

    def visit(name: str) -> None:
        if name in active:
            raise Reject(f"loop through block {name}")
        if name in done:
            return
        active.add(name)
        for target in succs[name]:
            visit(target)
        active.remove(name)
        done.append(name)

    visit(fn.entry)
    return done[::-1], preds


# A value is (width, bit-vector term, Bool term that is true when it is poison).
# A pair is a tuple of two values.
Value = tuple[int, str, str]


def fields(value) -> list[Value]:
    return list(value) if len(value) == 2 else [value]


def kind_of(value) -> str:
    kinds = [f"i{width}" for width, _, _ in fields(value)]
    return kinds[0] if len(kinds) == 1 else f"{{ {', '.join(kinds)} }}"


@dataclasses.dataclass(frozen=True)
class Pointer:
    """Possible targets as (Bool term, stack slot, byte offset)."""

    targets: list[tuple[str, Slot, int]]


@dataclasses.dataclass(eq=False)
class Slot:
    """A stack slot as one (8-bit term, poison term) per byte."""

    align: int
    data: list[tuple[str, str]]


class Encoder:
    """Turns a function into SMT definitions and a list of failure conditions.

    With `abstract`, products of two exact copies of `arg` refer to `square`.
    """

    def __init__(self, module: Module, abstract: bool = False):
        self.module = module
        self.abstract = abstract
        self.squared = False
        # Terms whose unsigned value is `arg`: itself and its zero extensions.
        self.copies = {"arg"}
        self.lines: list[str] = []
        self.failures: list[tuple[str, str]] = []
        self.path = "true"
        self.stack: list[str] = []
        self.visited: set[str] = set()
        self.count = 0

    def fresh(self) -> str:
        self.count += 1
        return f"t{self.count}"

    def bits(self, width: int, term: str) -> str:
        name = self.fresh()
        self.lines.append(f"(define-fun {name} () (_ BitVec {width}) {term})")
        return name

    def bool(self, term: str) -> str:
        name = self.fresh()
        self.lines.append(f"(define-fun {name} () Bool {term})")
        return name

    def product(self, a: str, b: str, width: int, total: int) -> str:
        """Returns the unsigned product of two `width`-bit terms, modulo 2 ** total."""
        if self.abstract and a in self.copies and b in self.copies:
            self.squared = True
            if total < 128:
                return f"((_ extract {total - 1} 0) square)"
            return "square" if total == 128 else f"((_ zero_extend {total - 128}) square)"
        if total == width:
            return f"(bvmul {a} {b})"
        extend = f"(_ zero_extend {total - width})"
        return f"(bvmul ({extend} {a}) ({extend} {b}))"

    def fail_if(self, reason: str, term: str) -> None:
        """Records that the proof must show `term` is false on this path."""
        self.failures.append((reason, self.bool(f"(and {self.path} {term})")))

    def function(self, name: str, args: list[Value], convention: str = "ccc") -> list[tuple[str, Value]]:
        """Encodes a call. Returns (path condition, value) for each `ret`."""
        fn = self.module.function(name)
        if name in self.stack:
            raise Reject(f"recursion through @{name}")
        if fn.convention != convention:
            raise Reject(f"calling convention of @{name} is {fn.convention}, expected {convention}")
        if [width for width, _ in fn.params] != [arg[0] for arg in args]:
            raise Reject(f"signature of @{name} does not match the call")
        # Stricter than LLVM, which allows poison for parameters without `noundef`.
        self.fail_if(f"passes poison to @{name}", any_of([poison for _, _, poison in args]))
        self.stack.append(name)
        self.visited.add(name)
        env = {param: arg for (_, param), arg in zip(fn.params, args)}
        blocks, preds = order(fn)
        edges: dict[str, dict[str, str]] = {block: {} for block in fn.blocks}
        returns: list[tuple[str, Value]] = []
        start = self.path
        for block in blocks:
            if block != fn.entry and not edges[block]:
                continue
            self.path = start if block == fn.entry else self.bool(any_of(list(edges[block].values())))
            try:
                for index, line in enumerate(fn.blocks[block]):
                    if line.startswith(("ret ", "br ", "switch ", "unreachable")):
                        if index != len(fn.blocks[block]) - 1:
                            raise Reject(f"code after a terminator in @{name}: {line}")
                        self.terminator(fn, block, line, env, edges, returns)
                        break
                    self.instruction(line, env, edges[block], preds[block])
                else:
                    raise Reject(f"block {block} of @{name} has no modelled terminator")
            except Unmodelled:
                self.fail_if(f"@{name} reaches unmodelled code: {line}", "true")
        self.stack.pop()
        self.path = self.bool(any_of([path for path, _ in returns]))
        return returns

    def terminator(self, fn, block, line, env, edges, returns) -> None:
        def edge(target: str, term: str) -> None:
            previous = edges[target].get(block, "false")
            edges[target][block] = self.bool(f"(or {previous} (and {self.path} {term}))")

        if line == "unreachable":
            self.fail_if("reaches `unreachable`", "true")
            return
        if match := re.fullmatch(rf"ret i(\d+) {OPERAND}", line):
            width, term, poison = self.value(env, match.group(2), int(match.group(1)))
            if f"i{width}" != fn.result:
                raise Reject(f"return width does not match the header: {line}")
            for attr in fn.ranges:
                poison = f"(or {poison} {self.outside(attr, width, term)})"
            self.fail_if("returns poison", poison)
            returns.append((self.path, (width, term, "false")))
            return
        if match := re.fullmatch(rf"ret ({PAIR}) %({NAME})", line):
            pair = self.pair(env, match.group(2), match.group(1))
            if match.group(1) != fn.result:
                raise Reject(f"return type does not match the header: {line}")
            self.fail_if("returns poison", any_of([poison for _, _, poison in pair]))
            returns.append((self.path, tuple((width, term, "false") for width, term, _ in pair)))
            return
        if match := re.fullmatch(rf"br {LABEL}", line):
            edge(match.group(1), "true")
            return
        if match := re.fullmatch(rf"br i1 {OPERAND}, {LABEL}, {LABEL}", line):
            _, term, poison = self.value(env, match.group(1), 1)
            self.fail_if("branches on poison", poison)
            edge(match.group(2), f"(= {term} #b1)")
            edge(match.group(3), f"(= {term} #b0)")
            return
        case = rf"i\d+ -?\d+, label %{NAME}"
        if match := re.fullmatch(rf"switch i(\d+) {OPERAND}, {LABEL} \[ ?((?:{case} ?)*)\]", line):
            width = int(match.group(1))
            _, term, poison = self.value(env, match.group(2), width)
            self.fail_if("switches on poison", poison)
            hits = []
            for value, target in re.findall(rf"i\d+ (-?\d+), {LABEL}", match.group(4)):
                hits.append(f"(= {term} {const(int(value), width)})")
                edge(target, hits[-1])
            edge(match.group(3), f"(not {any_of(hits)})")
            return
        raise Unmodelled

    def value(self, env: dict, token: str, width: int) -> Value:
        if token.startswith("%"):
            if token[1:] not in env:
                raise Reject(f"undefined value {token}")
            found = env[token[1:]]
            if isinstance(found, Pointer) or len(found) != 3 or found[0] != width:
                raise Reject(f"{token} is not an i{width}")
            return found
        if token in ("undef", "poison"):  # Poison is the stronger of the two.
            return width, const(0, width), "true"
        return width, const({"true": 1, "false": 0}.get(token) if token in ("true", "false") else int(token), width), "false"

    @staticmethod
    def pair(env: dict, name: str, kind: str) -> tuple[Value, Value]:
        found = env.get(name)
        if found is None or isinstance(found, Pointer) or len(found) != 2 or kind_of(found) != kind:
            raise Reject(f"%{name} is not a defined {kind}")
        return found

    @staticmethod
    def pointer(env: dict, name: str) -> Pointer:
        found = env.get(name)
        if not isinstance(found, Pointer):
            raise Unmodelled
        return found

    def access(self, pointer: Pointer, width: int, align: int) -> int:
        """Returns the byte count after checking bounds and alignment for every target."""
        if not self.module.little_endian:
            raise Reject("memory access needs a little-endian target datalayout")
        size = width // 8
        if width not in MEMORY_WIDTHS or align == 0:
            raise Unmodelled
        for _, slot, offset in pointer.targets:
            if offset + size > len(slot.data) or offset % align or slot.align % align:
                raise Unmodelled
        return size

    # Blocks are encoded in topological order and each runs at most once, so
    # guarding every store with its path condition gives the exact final bytes.
    def store(self, pointer: Pointer, value: Value, align: int) -> None:
        width, term, poison = value
        size = self.access(pointer, width, align)
        for cond, slot, offset in pointer.targets:
            here = self.bool(f"(and {self.path} {cond})")
            for index in range(size):
                old, old_poison = slot.data[offset + index]
                byte = f"((_ extract {8 * index + 7} {8 * index}) {term})"
                slot.data[offset + index] = (
                    self.bits(8, f"(ite {here} {byte} {old})"),
                    self.bool(f"(ite {here} {poison} {old_poison})"),
                )

    def load(self, pointer: Pointer, width: int, align: int) -> Value:
        size = self.access(pointer, width, align)
        term, poison = const(0, width), "true"
        for cond, slot, offset in pointer.targets:
            data = slot.data[offset : offset + size]
            whole = data[0][0] if size == 1 else f"(concat {' '.join(byte for byte, _ in reversed(data))})"
            term = f"(ite {cond} {whole} {term})"
            poison = f"(ite {cond} {any_of([bad for _, bad in data])} {poison})"
        return width, self.bits(width, term), self.bool(poison)

    @staticmethod
    def outside(attr: str, width: int, term: str) -> str:
        low, high = map(int, re.search(r"(-?\d+), (-?\d+)\)", attr).groups())
        return f"(bvuge (bvsub {term} {const(low, width)}) {const(high - low, width)})"

    def instruction(self, line: str, env: dict, incoming: dict[str, str], preds: set[str]) -> None:
        if match := re.fullmatch(rf"call void @llvm\.assume\(i1 (?:noundef )?{OPERAND}\)(?: #\d+)?", line.removeprefix("tail ")):
            _, term, poison = self.value(env, match.group(1), 1)
            self.fail_if("breaks llvm.assume", f"(or {poison} (= {term} #b0))")
            return
        if match := re.fullmatch(rf"store i(\d+) {OPERAND}, ptr %({NAME}), align (\d+)", line):
            value = self.value(env, match.group(2), int(match.group(1)))
            self.store(self.pointer(env, match.group(3)), value, int(match.group(4)))
            return
        match = re.fullmatch(rf"%({NAME}) = (.*)", line)
        if not match:
            raise Unmodelled
        name, rhs = match.groups()
        if name in env:
            raise Reject(f"%{name} is assigned twice")
        env[name] = self.expression(rhs, env, incoming, preds)

    def expression(self, rhs: str, env: dict, incoming: dict[str, str], preds: set[str]):
        if match := re.fullmatch(rf"(\w+)((?: (?:nuw|nsw|exact|disjoint))*) i(\d+) {OPERAND}, {OPERAND}", rhs):
            op, flags, width = match.group(1), set(match.group(2).split()), int(match.group(3))
            if op not in FLAGS or flags - FLAGS[op]:
                raise Unmodelled
            left, right = (self.value(env, match.group(i), width) for i in (4, 5))
            return self.binary(op, flags, left, right)

        if match := re.fullmatch(rf"icmp (samesign )?(\w+) i(\d+) {OPERAND}, {OPERAND}", rhs):
            same, pred, width = match.group(1), match.group(2), int(match.group(3))
            (_, a, pa), (_, b, pb) = (self.value(env, match.group(i), width) for i in (4, 5))
            if pred in ICMP:
                term = f"({ICMP[pred]} {a} {b})"
            elif pred in ("eq", "ne"):
                term = f"(= {a} {b})" if pred == "eq" else f"(not (= {a} {b}))"
            else:
                raise Unmodelled
            signs = f"(bvslt (bvxor {a} {b}) {const(0, width)})" if same else "false"
            return 1, self.bits(1, f"(ite {term} #b1 #b0)"), self.bool(f"(or {pa} {pb} {signs})")

        if match := re.fullmatch(rf"(zext|sext|trunc)((?: (?:nneg|nuw|nsw))*) i(\d+) {OPERAND} to i(\d+)", rhs):
            op, flags = match.group(1), set(match.group(2).split())
            old, new = int(match.group(3)), int(match.group(5))
            _, term, poison = self.value(env, match.group(4), old)
            allowed = {"zext": {"nneg"}, "sext": set(), "trunc": {"nuw", "nsw"}}[op]
            if flags - allowed or (new >= old if op == "trunc" else new <= old):
                raise Unmodelled
            if op != "trunc":
                bad = f"(bvslt {term} {const(0, old)})" if flags else "false"
                extend = "zero_extend" if op == "zext" else "sign_extend"
                wide = self.bits(new, f"((_ {extend} {new - old}) {term})")
                if op == "zext" and term in self.copies:
                    self.copies.add(wide)
                return new, wide, self.bool(f"(or {poison} {bad})")
            low = self.bits(new, f"((_ extract {new - 1} 0) {term})")
            bad = [f"(not (= ((_ zero_extend {old - new}) {low}) {term}))"] if "nuw" in flags else []
            bad += [f"(not (= ((_ sign_extend {old - new}) {low}) {term}))"] if "nsw" in flags else []
            return new, low, self.bool(any_of([poison, *bad]))

        if match := re.fullmatch(rf"select i1 {OPERAND}, i(\d+) {OPERAND}, i(\d+) {OPERAND}", rhs):
            width = int(match.group(2))
            _, cond, pc = self.value(env, match.group(1), 1)
            _, a, pa = self.value(env, match.group(3), width)
            _, b, pb = self.value(env, match.group(5), int(match.group(4)))
            term = self.bits(width, f"(ite (= {cond} #b1) {a} {b})")
            return width, term, self.bool(f"(or {pc} (ite (= {cond} #b1) {pa} {pb}))")

        if match := re.fullmatch(rf"freeze i(\d+) {OPERAND}", rhs):
            width = int(match.group(1))
            _, term, poison = self.value(env, match.group(2), width)
            anything = self.fresh()
            self.lines.append(f"(declare-const {anything} (_ BitVec {width}))")
            return width, self.bits(width, f"(ite {poison} {anything} {term})"), "false"

        pair = rf"\[ {OPERAND}, %({NAME}) \]"
        if match := re.fullmatch(rf"phi i(\d+) ({pair}(?:, {pair})*)", rhs):
            width = int(match.group(1))
            sources = {label: token for token, label in re.findall(pair, match.group(2))}
            if set(sources) != preds:
                raise Reject(f"phi does not match the predecessors: {rhs}")
            term, poison = const(0, width), "true"
            for label, path in incoming.items():
                _, a, pa = self.value(env, sources[label], width)
                term, poison = f"(ite {path} {a} {term})", f"(ite {path} {pa} {poison})"
            return width, self.bits(width, term), self.bool(poison)

        if match := re.fullmatch(rf"phi ptr (\[ %{NAME}, %{NAME} \](?:, \[ %{NAME}, %{NAME} \])*)", rhs):
            origins = {label: name for name, label in re.findall(rf"\[ %({NAME}), %({NAME}) \]", match.group(1))}
            if set(origins) != preds:
                raise Reject(f"phi does not match the predecessors: {rhs}")
            targets = []
            for label, path in incoming.items():
                for cond, slot, offset in self.pointer(env, origins[label]).targets:
                    targets.append((self.bool(f"(and {path} {cond})"), slot, offset))
            return Pointer(targets)

        if match := re.fullmatch(rf"extractvalue ({PAIR}) %({NAME}), ([01])", rhs):
            return self.pair(env, match.group(2), match.group(1))[int(match.group(3))]

        if match := re.fullmatch(rf"insertvalue ({PAIR}) (?:poison|%({NAME})), i(\d+) {OPERAND}, ([01])", rhs):
            kind, base, width, index = match.group(1), match.group(2), int(match.group(3)), int(match.group(5))
            widths = [int(item) for item in re.findall(r"\d+", kind)]
            if widths[index] != width:
                raise Reject(f"insertvalue has the wrong type: {rhs}")
            pair = list(self.pair(env, base, kind)) if base else [(item, const(0, item), "true") for item in widths]
            pair[index] = self.value(env, match.group(4), width)
            return tuple(pair)

        if match := re.fullmatch(r"alloca (i\d+|\{ i64, i64 \}), align (\d+)", rhs):
            width = 128 if match.group(1).startswith("{") else int(match.group(1)[1:])
            if width not in MEMORY_WIDTHS | {128} or match.group(1) == "i128":
                raise Unmodelled
            # Uninitialized bytes are undef. Poison is stronger, so it is a safe model.
            slot = Slot(int(match.group(2)), [(const(0, 8), "true")] * (width // 8))
            return Pointer([("true", slot, 0)])

        flags = r"(?: (?:inbounds|nusw|nuw))*"
        if match := re.fullmatch(rf"getelementptr{flags} i8, ptr %({NAME}), i64 (\d+)", rhs):
            moved = []
            for cond, slot, offset in self.pointer(env, match.group(1)).targets:
                if offset + int(match.group(2)) > len(slot.data):
                    raise Unmodelled
                moved.append((cond, slot, offset + int(match.group(2))))
            return Pointer(moved)

        tags = r"((?:, !range !\d+)?)((?:, !noundef !\d+)?)"
        if match := re.fullmatch(rf"load i(\d+), ptr %({NAME}), align (\d+){tags}", rhs):
            width = int(match.group(1))
            _, term, poison = self.load(self.pointer(env, match.group(2)), width, int(match.group(3)))
            if match.group(4):
                low_width, low, high_width, high = self.module.ranges.get(match.group(4).split("!")[-1], (0, 0, 0, 0))
                if (low_width, high_width) != (width, width) or low == high:
                    raise Unmodelled
                poison = self.bool(f"(or {poison} {self.outside(f'({low}, {high})', width, term)})")
            if match.group(5):
                self.fail_if("loads an undefined value", poison)
            return width, term, poison

        return self.call(rhs, env)

    def binary(self, op: str, flags: set[str], left: Value, right: Value) -> Value:
        (width, a, pa), (_, b, pb) = left, right
        zero = const(0, width)
        if op in ("udiv", "urem"):
            self.fail_if(f"{op} has a zero or poison divisor", f"(or {pb} (= {b} {zero}))")
        smt = {"shl": "bvshl", "lshr": "bvlshr", "ashr": "bvashr"}.get(op, f"bv{op}")
        term = self.bits(width, self.product(a, b, width, width) if op == "mul" else f"({smt} {a} {b})")
        bad = [pa, pb]
        if op in ("shl", "lshr", "ashr"):
            bad.append(f"(bvuge {b} {const(width, width)})")
        for flag in sorted(flags):
            if op == "mul" and flag == "nuw":
                bad.append(f"(not (= {self.product(a, b, width, 2 * width)} ((_ zero_extend {width}) {term})))")
            elif op in ("add", "sub", "mul"):
                extend = f"(_ {'zero' if flag == 'nuw' else 'sign'}_extend {width})"
                bad.append(f"(not (= ({smt} ({extend} {a}) ({extend} {b})) ({extend} {term})))")
            elif op == "shl":
                bad.append(f"(not (= ({'bvlshr' if flag == 'nuw' else 'bvashr'} {term} {b}) {a}))")
            elif op == "udiv":
                bad.append(f"(not (= (bvurem {a} {b}) {zero}))")
            elif op == "or":
                bad.append(f"(not (= (bvand {a} {b}) {zero}))")
            else:
                bad.append(f"(not (= (bvshl {term} {b}) {a}))")
        return width, term, self.bool(any_of(bad))

    def call(self, rhs: str, env: dict):
        match = re.fullmatch(
            rf"(?:(?:tail|notail|musttail) )?call ((?:\w+ )*)((?:{RANGE} )?)(i\d+|{PAIR}) "
            rf"@({NAME})\(([^()]*)\)((?: #\d+)?)",
            rhs,
        )
        if not match or set(match.group(1).split()) - PLAIN_ATTRS - CONVENTIONS or self.module.noreturn(match.group(6)):
            raise Unmodelled
        words, limits, kind, callee = match.group(1).split(), match.group(2), match.group(3), match.group(4).strip('"')
        args: list[Value] = []
        for arg in filter(None, match.group(5).split(", ")):
            parts = re.fullmatch(rf"i(\d+)((?: (?:noundef|zeroext|signext))*) {OPERAND}", arg)
            if not parts:
                raise Unmodelled
            args.append(self.value(env, parts.group(3), int(parts.group(1))))
            if "noundef" in parts.group(2):
                self.fail_if(f"passes poison to @{callee}", args[-1][2])

        operations = r"u(?:add|sub|mul)\.with\.overflow|u(?:add|sub)\.sat|umin|umax|fsh[lr]"
        intrinsic = re.fullmatch(rf"llvm\.({operations})\.i(\d+)", callee)
        if intrinsic:
            op, width = intrinsic.group(1), int(intrinsic.group(2))
            funnel = op.startswith("fsh")
            if [arg[0] for arg in args] != [width] * (3 if funnel else 2):
                raise Reject(f"signature of @{callee} does not match the call")
            (_, a, pa), (_, b, pb) = args[:2]
            poison = self.bool(any_of([arg[2] for arg in args]))
            if funnel:
                # The shift amount is taken modulo the width.
                amount = f"((_ zero_extend {width}) (bvurem {args[2][1]} {const(width, width)}))"
                smt, high = ("bvshl", 2 * width - 1) if op == "fshl" else ("bvlshr", width - 1)
                shifted = f"({smt} (concat {a} {b}) {amount})"
                result = (width, self.bits(width, f"((_ extract {high} {high - width + 1}) {shifted})"), poison)
            elif op == "uadd.sat":
                total = self.bits(width, f"(bvadd {a} {b})")
                term = self.bits(width, f"(ite (bvult {total} {a}) {const(-1, width)} {total})")
                result = (width, term, poison)
            elif op == "usub.sat":
                term = self.bits(width, f"(ite (bvult {a} {b}) {const(0, width)} (bvsub {a} {b}))")
                result = (width, term, poison)
            elif op in ("umin", "umax"):
                term = self.bits(width, f"(ite (bvult {a} {b}) {a} {b})" if op == "umin" else f"(ite (bvult {a} {b}) {b} {a})")
                result = (width, term, poison)
            else:
                smt = f"bv{op[1:4]}"
                extend = f"(_ zero_extend {width})"
                if smt == "bvmul":
                    low, full = self.product(a, b, width, width), self.product(a, b, width, 2 * width)
                else:
                    low, full = f"({smt} {a} {b})", f"({smt} ({extend} {a}) ({extend} {b}))"
                term = self.bits(width, low)
                fits = f"(= {full} ({extend} {term}))"
                result = ((width, term, poison), (1, self.bits(1, f"(ite {fits} #b0 #b1)"), poison))
        elif callee in self.module.raw:
            convention = next((word for word in words if word in CONVENTIONS), "ccc")
            returns = self.function(callee, args, convention)
            merged = []
            for index, item in enumerate(re.findall(r"\d+", self.module.function(callee).result)):
                term = const(0, int(item))
                for path, value in returns:
                    term = f"(ite {path} {fields(value)[index][1]} {term})"
                merged.append((int(item), self.bits(int(item), term), "false"))
            result = merged[0] if len(merged) == 1 else tuple(merged)
        else:
            raise Unmodelled

        if kind_of(result) != kind:
            raise Reject(f"result type of @{callee} does not match the call")
        if limits:
            if len(result) != 3:
                raise Unmodelled
            width, term, poison = result
            result = (width, term, self.bool(f"(or {poison} {self.outside(limits, width, term)})"))
        return result


class Solver:
    def __init__(self, command: str, seconds: int):
        self.command, self.seconds = command, seconds

    def output(self, script: str) -> str:
        try:
            run = subprocess.run(
                [self.command, "-in", f"-T:{self.seconds}"], input=script, text=True, capture_output=True, check=False
            )
        except OSError as error:
            raise Reject(f"cannot run solver {self.command}: {error}") from error
        if run.returncode != 0 or run.stderr.strip():
            raise Reject(f"solver failed: {(run.stdout + run.stderr).strip()[:400]}")
        return run.stdout.strip()

    def run(self, script: str) -> str:
        answer = self.output(script)
        if answer not in ("sat", "unsat"):
            raise Reject(f"solver gave no answer: {answer[:400]}")
        return answer


@dataclasses.dataclass
class Result:
    name: str
    proved: bool
    reasons: list[str]
    counterexample: int | None
    visited: list[str]
    method: str  # The model that decided the result: "concrete" or "any square".


def production_symbol(module: Module, name: str) -> str:
    """Finds the one linked definition of a function in namespace `guillotine`."""
    found = [symbol for symbol in module.raw if re.fullmatch(MANGLED.format(name=name), symbol)]
    if len(found) != 1:
        raise Reject(f"{len(found)} definitions match production function {name}, expected 1")
    if not module.raw[found[0]][0].startswith(("define internal fastcc ", "define hidden fastcc ")):
        raise Reject(f"@{found[0]} is not an internal fastcc or hidden fastcc definition")
    return found[0]


class Problem:
    """One function against its specification, in the concrete or the abstract model."""

    def __init__(self, module: Module, name: str, spec: Spec, convention: str, abstract: bool):
        self.spec = spec
        self.encoder = encoder = Encoder(module, abstract)
        self.returns = encoder.function(name, [(64, "arg", "false")], convention)
        if module.function(name).result != "i64":
            raise Reject(f"signature of @{name} does not return i64")
        self.failures = list(encoder.failures)
        for path, (_, term, _) in self.returns:
            differs = encoder.bool(f"(and {path} (not (= {term} {spec.result})))")
            self.failures.append(("result differs from the specification", differs))
        self.failures.append(("does not return", encoder.bool(f"(not {encoder.path})")))

    def query(self, terms: list[str], point: int | None = None) -> str:
        """Asks whether any term can be true, for every input or only for `point`."""
        # Fixing the high bits to zero keeps bounded multiplications cheap.
        bits = self.spec.limit.bit_length()
        kind = f"(_ BitVec {bits})"
        fixed = f"(define-fun input () {kind} {const(point or 0, bits)})"
        return "\n".join(
            [
                f"(declare-const input {kind})" if point is None else fixed,
                f"(define-fun arg () (_ BitVec 64) ((_ zero_extend {64 - bits}) input))",
                f"(assert (bvule input {const(self.spec.limit, bits)}))",
                ANY_SQUARE if self.encoder.abstract else EXACT_SQUARE,
                *self.encoder.lines,
                f"(assert {any_of(terms)})",
                "(check-sat)\n",
            ]
        )

    def search(self, solver: Solver, point: int | None = None) -> tuple[int, list[str]] | None:
        """Returns an input that fails and the reasons, or None if the solver proves there is none."""
        terms = [term for _, term in self.failures]
        query = self.query(terms, point)
        if solver.run(query) == "unsat":
            return None
        answer = solver.output(f"{query}(get-value (input {' '.join(terms)}))\n")
        if point is None:
            found = re.search(r"\(input #([xb])([0-9a-f]+)\)", answer)
            if not found:
                raise Reject(f"cannot read the counterexample: {answer[:400]}")
            point = int(found.group(2), 16 if found.group(1) == "x" else 2)
        true = set(re.findall(r"\((t\d+) true\)", answer))
        return point, list(dict.fromkeys(reason for reason, term in self.failures if term in true))


def verify(module: Module, name: str, solver: Solver, spec: Spec | None = None, convention: str = "ccc") -> Result:
    """Proves or refutes one function. Only the concrete model can refute it."""
    spec = spec or SPECS[name]
    concrete = Problem(module, name, spec, convention, abstract=False)
    visited = sorted(concrete.encoder.visited)
    # Large inputs first, because they reach overflow and saturation paths.
    points = {0, 1, 31, 32, 33, spec.limit, *spec.probes}
    probes = sorted((point for point in points if point <= spec.limit), reverse=True)

    # With the input fixed there is no multiplication left to solve, so wrong code fails quickly.
    for point in probes:
        if found := concrete.search(solver, point):
            return Result(name, False, found[1], found[0], visited, "concrete")

    method = "concrete"
    stronger = Problem(module, name, spec, convention, abstract=True)
    if stronger.encoder.squared or re.search(r"\bsquare\b", spec.result):
        candidate = stronger.search(solver)
        if candidate is None:
            method = "any square"
        elif found := concrete.search(solver, candidate[0]):
            return Result(name, False, found[1], found[0], visited, "concrete")
    # Without an abstract proof, the exact model has to settle every input itself.
    if method == "concrete" and (found := concrete.search(solver)):
        return Result(name, False, found[1], found[0], visited, "concrete")

    # The concrete encoding must refute a wrong specification, or `unsat` is vacuous.
    wrong = [
        f"(and {path} (not (= {term} (bvadd {spec.result} (_ bv1 64)))))" for path, (_, term, _) in concrete.returns
    ]
    if not any(solver.run(concrete.query(wrong, point)) == "sat" for point in (*probes, None)):
        raise Reject(f"@{name}: the encoding also accepts a wrong specification")
    return Result(name, True, [], None, visited, method)


def mutants(line: str) -> str | None:
    """Changes the meaning of one instruction and drops its flags."""
    swaps = {"add": "sub", "sub": "add", "mul": "add", "lshr": "shl", "shl": "lshr", "and": "or", "or": "and"}
    preds = {"eq": "ne", "ne": "eq", "ult": "uge", "uge": "ult", "ugt": "ule", "ule": "ugt"}
    calls = {"umul": "uadd", "uadd": "usub", "usub": "uadd"}
    if match := re.search(r"= (add|sub|mul|lshr|shl|and|or)((?: (?:nuw|nsw|exact|disjoint))*) i", line):
        return f"{line[: match.start()]}= {swaps[match.group(1)]} i{line[match.end() :]}"
    if match := re.search(r"= icmp (?:samesign )?(eq|ne|ult|uge|ugt|ule) ", line):
        return f"{line[: match.start()]}= icmp {preds[match.group(1)]} {line[match.end() :]}"
    if match := re.search(r"@llvm\.(umul|uadd|usub)\.with", line):
        return f"{line[: match.start(1)]}{calls[match.group(1)]}{line[match.end(1) :]}"
    if match := re.search(r"@llvm\.(uadd|usub)\.sat|@llvm\.(fshl|fshr)\.", line):
        other = {"uadd": "usub", "usub": "uadd", "fshl": "fshr", "fshr": "fshl"}
        group = match.lastindex
        return f"{line[: match.start(group)]}{other[match.group(group)]}{line[match.end(group) :]}"
    return None


def mutate(
    ir: str, name: str, solver: Solver, spec: Spec | None = None, convention: str = "ccc"
) -> tuple[int, list[str]]:
    """Returns how many mutants the solver refuted, and the ones it still proved."""
    killed, survived = 0, []
    for fn in verify(Module(ir), name, solver, spec, convention).visited:
        body = Module(ir).raw[fn][1]
        for index, line in enumerate(body):
            changed = mutants(line)
            if changed is None:
                continue
            module = Module(ir)
            module.raw[fn][1][index] = changed
            if verify(module, name, solver, spec, convention).proved:
                survived.append(f"@{fn}: {line} -> {changed}")
            else:
                killed += 1
    return killed, survived


def digest(paths: list[Path], root: Path) -> dict[str, str]:
    return {str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest() for path in paths}


def package_sources(root: Path) -> list[Path]:
    return [root / "package.blood", *sorted(path for path in (root / "src").rglob("*") if path.is_file())]


def artifact(path: Path) -> dict[str, str]:
    return {"path": str(path), "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}


def tool(name: str) -> str:
    found = shutil.which(name)
    if not found:
        raise Reject(f"cannot find {name}")
    return os.path.abspath(found)


def version(command: str) -> str:
    return subprocess.run([command, "--version"], check=True, capture_output=True, text=True).stdout.strip()


@dataclasses.dataclass(frozen=True)
class Definition:
    """One definition of a proof target in a captured file."""

    path: Path
    name: str
    symbol: str
    linkage: str
    # The return type, parameters, attributes and body, then the module-level lines they refer to.
    # Function alignment is left out: it places the code and does not change what it computes.
    content: tuple[str, dict[str, str]]


def captured_definitions(path: Path) -> list[Definition]:
    """Finds every definition of a proof target. Rejects forms that it cannot compare."""
    text = path.read_text()
    mangled = MANGLED.format(name=f"(?P<name>{'|'.join(PROOF_TARGETS)})")
    if match := re.search(rf'^[ \t]*@"?{mangled}"?[ \t]*=', text, re.M):
        raise Reject(f"captured IR defines {match['name']} as an alias or a variable")
    headers = list(re.finditer(rf'^[ \t]*define\b(?P<words>[^@\n]*)@"?(?P<symbol>{mangled})"?(?P<rest>\(.*)$', text, re.M))
    if not headers:
        return []

    # Numbers such as #0 and !0 are local to a module, so equal text is not enough.
    token = re.compile(rf"#\d+|!\d+|[%@]{NAME}")
    lines = re.finditer(rf"^(?:attributes )?(#\d+|!\d+|[%@]{NAME}) = .*$", text, re.M)
    table = {line[1]: line[0] for line in lines}
    found = []
    for header in headers:
        name = header["name"]
        words = re.fullmatch(r" (internal|hidden|available_externally) fastcc (.*)", header["words"])
        if not words:
            raise Reject(f"captured IR has a definition of {name} with unsupported linkage: {header[0]}")
        end = re.compile(r"^\}$", re.M).search(text, header.end())
        if not header["rest"].endswith(" {") or not end:
            raise Reject(f"cannot parse the captured definition of {name}")
        rest = re.sub(r" align \d+(?=(?: #\d+)* \{$)", "", header["rest"])
        code = f"{words[2]}{rest}{text[header.end() : end.end()]}"
        references: dict[str, str] = {}
        todo = token.findall(code)
        while todo:
            item = todo.pop()
            if item in table and item not in references:
                references[item] = table[item]
                todo += token.findall(table[item])
        found.append(Definition(path, name, header["symbol"], words[1], (code, references)))
    return found


def copy_matches(copy: Definition, real: Definition) -> bool:
    """Checks a copy that clang may inline against the definition that is linked.

    Blood omits `willreturn mustprogress` from the header of some copies. Such a
    copy promises less about the same code, so it allows no optimization that the
    linked definition forbids. Every other difference is refused.
    """
    if copy.content == real.content:
        return True
    code, references = real.content
    header, newline, body = code.partition("\n")
    weaker = re.sub(r" willreturn mustprogress(?=(?: #\d+)* \{$)", "", header)
    return copy.content == (weaker + newline + body, references)


def select_capture(directory: Path) -> list[Path]:
    """Returns the captured files with the linked definitions of the proof targets.

    Each target has one linked definition. Any file may also hold
    `available_externally` copies of a hidden definition. They are never linked,
    but clang may inline them, so each must match. The files are in hash order,
    because their captured names are random.
    """
    unique = {hashlib.sha256(path.read_bytes()).hexdigest(): path for path in sorted(directory.iterdir())}
    definitions = [definition for path in unique.values() for definition in captured_definitions(path)]
    chosen = set()
    for name in PROOF_TARGETS:
        found = [definition for definition in definitions if definition.name == name]
        if not found and name not in PRODUCTION:
            continue
        linked = [definition for definition in found if definition.linkage != "available_externally"]
        if len(linked) != 1:
            raise Reject(f"captured IR has {len(linked)} linked definitions of {name}, expected 1")
        real = linked[0]
        if any(definition.symbol != real.symbol for definition in found):
            raise Reject(f"captured definitions of {name} have different symbols")
        if len(found) > 1 and real.linkage != "hidden":
            raise Reject(f"{name} has copies in other modules, so its definition must be hidden")
        if any(definition is not real and not copy_matches(definition, real) for definition in found):
            raise Reject(f"captured definitions of {name} disagree")
        chosen.add(real.path)
    return [path for _, path in sorted(unique.items()) if path in chosen]


def link_modules(modules: list[Path], opt: str, raw: Path) -> dict | None:
    """Writes one module to `raw`. Several are joined by the `llvm-link` next to `opt`.

    The modules must be in the directory of `raw`. Returns a record of the link,
    or None if there was nothing to link.
    """
    if len(modules) == 1:
        shutil.copyfile(modules[0], raw)
        return None
    targets = {tuple(sorted(re.findall(r"^target .*$", path.read_text(), re.M))) for path in modules}
    if len(targets) != 1:
        raise Reject("the modules to link have different targets")
    linker = artifact(Path(tool(str(Path(opt).with_name("llvm-link")))))
    # Relative names keep the build directory out of the command and the output.
    command = [linker["path"], "-S", *(path.name for path in modules), "-o", raw.name]
    subprocess.run(command, check=True, cwd=raw.parent)
    record = {**linker, "version": version(linker["path"]), "command": command}
    if artifact(Path(linker["path"])) != linker:
        raise Reject("llvm-link changed during the build")

    # The linker drops copies. It must not drop, rename or relink a target.
    definitions = [definition for path in modules for definition in captured_definitions(path)]
    want = sorted((item.symbol, item.linkage) for item in definitions if item.linkage != "available_externally")
    if sorted((item.symbol, item.linkage) for item in captured_definitions(raw)) != want:
        raise Reject("llvm-link changed the definitions of the proof targets")
    return record


def build(args: argparse.Namespace) -> dict:
    """Builds the library from a fresh copy and writes normalized IR to `args.ir`."""
    blood, cc, opt = tool(args.blood), tool(args.cc), tool(args.opt)
    ir = args.ir.resolve()
    work = Path(tempfile.mkdtemp(prefix=f"{ir.name}.build-", dir=ir.parent))
    package, captured = work / "package", work / "captured"
    package.mkdir()
    captured.mkdir()
    shutil.copy2(args.build / "package.blood", package / "package.blood")
    shutil.copytree(args.build / "src", package / "src")
    sources = digest(package_sources(package), package)

    wrapper = work / "clang"
    wrapper.write_text(WRAPPER.format(captured=shlex.quote(str(captured)), cc=shlex.quote(cc)))
    wrapper.chmod(0o755)
    # A warm object cache skips clang, which would leave nothing to capture.
    environment = {
        "BLOOD_KEEP_STAGE": "1",
        "BLOOD_OBJ_CACHE": "0",
        "BLOOD_RELEASE_CC": "clang",
        "BLOOD_CC": str(wrapper),
    }
    library = work / f"libguillotine_blood.{'dylib' if sys.platform == 'darwin' else 'so'}"
    header = work / "guillotine_blood.h"
    command = [blood, "build", "guillotine", "--release", "--emit", "cdylib"]
    command += ["--emit-header", str(header), "-o", str(library)]
    subprocess.run(command, check=True, cwd=package, env={**os.environ, **environment})
    if digest(package_sources(package), package) != sources:
        raise Reject("the Blood sources changed during the build")

    raw = work / "raw.ll"
    modules = []
    for index, path in enumerate(select_capture(captured)):
        modules.append(work / f"module-{index}.ll")
        shutil.copyfile(path, modules[-1])
    raw_inputs = [artifact(path) for path in modules]
    link = link_modules(modules, opt, raw)
    if [artifact(path) for path in modules] != raw_inputs:
        raise Reject("the captured modules changed during the build")
    normalize = [opt, "-S", f"-passes={PASSES}", str(raw), "-o", str(ir)]
    subprocess.run(normalize, check=True)
    return {
        "sources": sources,
        "command": command,
        "environment": environment,
        "inherited_blood_variables": sorted(key for key in os.environ if key.startswith("BLOOD_")),
        "normalize_command": normalize,
        "raw_inputs": raw_inputs,
        "link": link,
        "raw_ir": artifact(raw),
        "library": artifact(library),
        "header": artifact(header),
        "versions": {"blood": version(blood), "cc": version(cc), "opt": version(opt)},
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ir", type=Path, help="LLVM IR file to verify; --build writes it first")
    parser.add_argument("--build", type=Path, metavar="PKG", help="build this package; implies --production")
    parser.add_argument("--production", action="store_true", help="prove the internal functions in normalized IR")
    parser.add_argument("--blood", default="blood", help="Blood compiler")
    parser.add_argument("--cc", default="/usr/bin/clang", help="C compiler that Blood runs through the capture wrapper")
    default_opt = HOMEBREW_OPT if Path(HOMEBREW_OPT).exists() else "opt"
    parser.add_argument("--opt", default=default_opt, help="LLVM opt used to normalize the captured IR")
    parser.add_argument("--z3", default="z3", help="Z3 binary")
    parser.add_argument("--timeout", type=int, default=120, help="seconds per solver query")
    parser.add_argument("--mutants", action="store_true", help="also require mutants of this IR to be refuted")
    parser.add_argument("--report", type=Path, help="write a JSON report")
    args = parser.parse_args(argv)

    solver = Solver(args.z3, args.timeout)
    report: dict = {"passed": False, "build": None, "functions": {}}
    report["verifier_sha256"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    failed = False
    try:
        if args.report:
            args.report.unlink(missing_ok=True)
        if args.build:
            args.ir.unlink(missing_ok=True)
            report["build"] = build(args)
        data = args.ir.read_bytes()
        ir = data.decode()
        report["ir_sha256"] = hashlib.sha256(data).hexdigest()
        report["solver"] = version(tool(args.z3))
        module = Module(ir)
    except (Reject, OSError, UnicodeError, shutil.Error, subprocess.CalledProcessError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        if args.report:
            report["error"] = str(error)
            args.report.write_text(json.dumps(report, indent=2) + "\n")
        return 1

    production = bool(args.build or args.production)
    convention = "fastcc" if production else "ccc"
    for name, spec in (PRODUCTION if production else SPECS).items():
        entry: dict = {"proved": False, "limit": spec.limit}
        report["functions"][name] = entry
        try:
            symbol = production_symbol(module, name) if production else name
            result = verify(module, symbol, solver, spec, convention)
            entry.update(dataclasses.asdict(result))
            # These bodies are the compiler's copies of definitions linked from elsewhere.
            entry["external_bodies"] = [fn for fn in result.visited if " available_externally " in module.raw[fn][0]]
            ok = result.proved
            detail = "" if ok else f" at input {result.counterexample}: {'; '.join(result.reasons)}"
            print(f"{'PROVED' if ok else 'REFUTED'} @{symbol} for 0..{spec.limit}{detail}")
            if ok and args.mutants:
                killed, survived = mutate(ir, symbol, solver, spec, convention)
                entry["mutants"] = {"killed": killed, "survived": survived}
                print(f"  mutants: {killed} refuted, {len(survived)} survived")
                for mutant in survived:
                    print(f"  survived: {mutant}")
                ok = killed > 0 and not survived
            failed |= not ok
        except Reject as error:
            entry["error"] = str(error)
            print(f"FAIL @{name}: {error}", file=sys.stderr)
            failed = True

    if args.report:
        report["passed"] = not failed
        args.report.write_text(json.dumps(report, indent=2) + "\n")
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
