#!/usr/bin/env python3
"""
Guillotine standalone SMT-LIB2 verification suite.

Generates one self-contained, human-readable `.smt2` file per theorem into
`verify/smt/proofs/`, solves each with Bitwuzla (primary) and/or Z3, and audits
`src/opcodes/opcode_data.zig` against the Cancun/Osaka opcode specification.

Every theorem file asserts its hypotheses and the NEGATION of its claim, so the
expected answer is `unsat` (no counterexample exists over the full bit-precise
input space). Every theorem with hypotheses also gets a vacuity file in
`proofs/vacuity/` that asserts only the hypotheses; its expected answer is `sat`,
which proves the hypotheses are not contradictory (a contradictory hypothesis
set would make any claim vacuously `unsat`).

Replay any proof by hand:
    bitwuzla verify/smt/proofs/sdiv_branchless_equiv.smt2
    z3       verify/smt/proofs/sdiv_branchless_equiv.smt2

Model drift guard: the Zig source text of every modeled function is hashed and
compared with `verify/smt/model_pins.json`. A changed function fails the suite
until a human re-reviews the SMT model and runs `--update-pins`. A missing
pin file also fails; only `--update-pins` creates it.

Dependencies: Python 3 standard library, `bitwuzla` and/or `z3` on PATH.
"""

from __future__ import annotations

import argparse
import ast
import concurrent.futures
import dataclasses
import hashlib
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable, Dict, List, Optional, Sequence, Tuple

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
PROOFS = HERE / "proofs"
PINS_FILE = HERE / "model_pins.json"

VERIFIED_OPS = "src/core/verified_ops.zig"
OPCODE_DATA = "src/opcodes/opcode_data.zig"
OPCODE_ENUM = "src/opcodes/opcode.zig"
GAS_CONSTANTS = "lib/voltaire/src/primitives/gas_constants.zig"
ARITH_SYN = "src/instructions/handlers_arithmetic_synthetic.zig"
BITWISE_SYN = "src/instructions/handlers_bitwise_synthetic.zig"
ADV_SYN = "src/instructions/handlers_advanced_synthetic.zig"
MEMORY_SYN = "src/instructions/handlers_memory_synthetic.zig"
MEMORY_HANDLERS = "src/instructions/handlers_memory.zig"
FUSED_LIMB_OPS = "src/instructions/fused_limb_ops.zig"
HANDLER_ABI = "src/preprocessor/handler_abi.zig"
DISPATCH = "src/preprocessor/dispatch.zig"
BYTECODE = "src/bytecode/bytecode.zig"
BYTECODE_ANALYZE = "src/bytecode/bytecode_analyze.zig"
STACK = "src/stack/stack.zig"

# ---------------------------------------------------------------------------
# Zig source extraction (read-only)
# ---------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class SourceRef:
    path: str
    fn: str


_source_cache: Dict[str, str] = {}


def read_source(rel: str) -> str:
    if rel not in _source_cache:
        _source_cache[rel] = (REPO / rel).read_text()
    return _source_cache[rel]


def extract_fn(ref: SourceRef) -> Tuple[int, str]:
    """Return (1-based line, full text) of `fn <name>(` in `ref.path` by brace matching."""
    text = read_source(ref.path)
    m = re.search(r"^[ \t]*(?:pub )?(?:inline )?fn " + re.escape(ref.fn) + r"\(", text, re.M)
    if not m:
        raise LookupError(f"{ref.path}: function `{ref.fn}` not found (model is stale)")
    start = m.start()
    brace = text.index("{", m.end())
    depth = 0
    i = brace
    while i < len(text):
        c = text[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                break
        i += 1
    line = text.count("\n", 0, start) + 1
    return line, text[start : i + 1]


def fn_hash(ref: SourceRef) -> str:
    _, body = extract_fn(ref)
    normalized = "\n".join(l.rstrip() for l in body.strip().splitlines())
    return hashlib.sha256(normalized.encode()).hexdigest()[:16]


# ---------------------------------------------------------------------------
# SMT-LIB2 text helpers
# ---------------------------------------------------------------------------


def bv(value: int, width: int) -> str:
    """Bit-vector literal: hex when width is a multiple of 4, else binary."""
    value &= (1 << width) - 1
    if width % 4 == 0:
        return "#x" + format(value, "0" + str(width // 4) + "x")
    return "#b" + format(value, "0" + str(width) + "b")


def w(value: int) -> str:
    return bv(value, 256)


def zext(term: str, from_w: int, to_w: int) -> str:
    if to_w == from_w:
        return term
    return f"((_ zero_extend {to_w - from_w}) {term})"


def conj(terms: Sequence[str]) -> str:
    if not terms:
        return "true"
    if len(terms) == 1:
        return terms[0]
    return "(and\n    " + "\n    ".join(terms) + ")"


MIN256 = w(1 << 255)
ONES256 = w((1 << 256) - 1)

COMMON_DEFS = """(define-sort Word () (_ BitVec 256))"""

# Branchless two's-complement helpers transcribed from verified_ops.zig.
ABS_TWO_COMP = f"""; verified_ops.zig absTwoComp: sign = x >> 255; mask = 0 -% sign; (x ^ mask) -% mask
(define-fun absTwoComp ((x Word)) Word
  (let ((mask (bvsub {w(0)} (bvlshr x {w(255)}))))
    (bvsub (bvxor x mask) mask)))"""

SPEC_ABS = f"""; Yellow Paper |x| for a two's-complement word, as an unsigned word (|MIN| = 2^255).
(define-fun specAbs ((x Word)) Word
  (ite (bvslt x {w(0)}) (bvneg x) x))"""


def clz_chain(var: str) -> str:
    """EIP-7939 CLZ as a priority chain: index of the highest set bit from bit 255; 256 if none."""
    out = w(256)
    for k in range(256):  # build from bit 0 outward so bit 255 is the outermost test
        bit = k
        out = f"(ite (= ((_ extract {bit} {bit}) {var}) #b1) {w(255 - bit)} {out})"
    return out


def clz_binary_search_fun(name: str) -> str:
    """Zero-defined `llvm.ctlz.i256(x, false)` lowered as the Hacker's Delight binary search."""
    lines = [f"(define-fun {name} ((x0 Word)) Word"]
    lets = []
    x, n = "x0", w(0)
    depth = 0
    for i, s in enumerate([128, 64, 32, 16, 8, 4, 2, 1]):
        z = f"z{i}"
        lets.append(f"  (let (({z} (= (bvlshr {x} {w(256 - s)}) {w(0)})))")
        lets.append(
            f"  (let ((n{i + 1} (ite {z} (bvadd {n} {w(s)}) {n})) (x{i + 1} (ite {z} (bvshl {x} {w(s)}) {x})))"
        )
        x, n = f"x{i + 1}", f"n{i + 1}"
        depth += 2
    lets.append(f"    (bvadd {n} (bvsub {w(1)} (bvlshr {x} {w(255)})))" + ")" * depth + ")")
    return "\n".join(lines + lets)


# ---------------------------------------------------------------------------
# Theorem model
# ---------------------------------------------------------------------------


@dataclasses.dataclass
class Theorem:
    name: str
    claim: str
    logic: str
    decls: str  # declare-const / declare-fun / define-fun block
    hyps: List[Tuple[str, str]]  # (label, term)
    goal: str
    sources: List[SourceRef]
    notes: str = ""
    structural_error: str = ""  # set when Python-level structure (e.g. stack shape) mismatches
    # Minimum per-query solver budget in seconds; --timeout applies when larger.
    timeout: int = 0
    # Solver this theorem must run on, whatever --solver says. Set for theorems over
    # mathematical integers (QF_NIA), which Bitwuzla does not accept.
    solver: str = ""

    def render(self, vacuity: bool) -> str:
        status = "sat" if vacuity else "unsat"
        out: List[str] = []
        out.append(";; " + "=" * 74)
        out.append(f";; Theorem : {self.name}" + ("  [VACUITY CHECK]" if vacuity else ""))
        out.append(";; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)")
        out.append(";; Claim   :")
        for l in self.claim.strip().splitlines():
            out.append(";;   " + l)
        if self.notes:
            out.append(";; Notes   :")
            for l in self.notes.strip().splitlines():
                out.append(";;   " + l)
        if vacuity:
            out.append(";; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses")
            out.append(";; are consistent, so the companion `unsat` proof is not vacuous.")
        else:
            out.append(";; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no")
            out.append(";;           counterexample exists over the whole input space.")
        out.append(";; Modeled Zig source:")
        for ref in self.sources:
            line, body = extract_fn(ref)
            out.append(f";; --- {ref.path}:{line} ({ref.fn})")
            for l in body.splitlines():
                out.append(";;   | " + l)
        out.append(";; " + "=" * 74)
        out.append("(set-info :smt-lib-version 2.6)")
        out.append(f"(set-info :status {status})")
        out.append(f"(set-logic {self.logic})")
        # The Word sort is a bit-vector sort; integer-only logics have no such sort.
        if "BV" in self.logic:
            out.append(COMMON_DEFS)
        out.append("")
        out.append(self.decls.strip())
        out.append("")
        if self.hyps:
            out.append(";; ---- Hypotheses")
            for label, term in self.hyps:
                out.append(f"; {label}")
                out.append(f"(assert {term})")
            out.append("")
        if not vacuity:
            out.append(";; ---- Negated claim (a model would be a counterexample)")
            out.append(f"(assert (not {self.goal}))")
        out.append("(check-sat)")
        out.append("(exit)")
        return "\n".join(out) + "\n"


THEOREMS: List[Theorem] = []


def theorem(t: Theorem) -> None:
    THEOREMS.append(t)


def src(path: str, *fns: str) -> List[SourceRef]:
    return [SourceRef(path, f) for f in fns]


# ---------------------------------------------------------------------------
# SDIV / SMOD (QF_UFBV, uninterpreted unsigned divide / remainder)
# ---------------------------------------------------------------------------


def uf_axioms(fn: str, args: List[Tuple[str, str]], at_one_is_x: bool) -> List[Tuple[str, str]]:
    """Ground instances of `f(x,0) = 0` and `f(x,1) = x` (div) or `f(x,1) = 0` (rem)."""
    hyps = []
    for x, y in args:
        app = f"({fn} {x} {y})"
        hyps.append((f"axiom {fn}(x, 0) = 0  at x = {x}", f"(=> (= {y} {w(0)}) (= {app} {w(0)}))"))
        one = x if at_one_is_x else w(0)
        tag = "x" if at_one_is_x else "0"
        hyps.append((f"axiom {fn}(x, 1) = {tag}  at x = {x}", f"(=> (= {y} {w(1)}) (= {app} {one}))"))
    return hyps


theorem(
    Theorem(
        name="sdiv_branchless_equiv",
        claim=f"""For ALL 2^512 (top, second): Guillotine's branchless SDIV
  sdivFromUnsignedQuotient(top, second, udiv(absTwoComp(top), absTwoComp(second)))
equals the Yellow Paper SDIV:
  0                                  if second = 0
  -2^255                             if top = -2^255 and second = -1
  sgn(top*second) * floor(|top|/|second|)  otherwise.
udiv is UNINTERPRETED; the only facts used are udiv(x,0)=0 and udiv(x,1)=x.
The fast path contains no second==0 or MIN/-1 branch.""",
        logic="QF_UFBV",
        decls=f"""(declare-fun udiv ((Word) (Word)) Word)
(declare-const top Word)
(declare-const second Word)
{ABS_TWO_COMP}
{SPEC_ABS}
; verified_ops.zig sdivFromUnsignedQuotient
(define-fun sdivFast ((top Word) (second Word)) Word
  (let ((q (udiv (absTwoComp top) (absTwoComp second))))
  (let ((result_mask (bvsub {w(0)} (bvxor (bvlshr top {w(255)}) (bvlshr second {w(255)})))))
    (bvsub (bvxor q result_mask) result_mask))))
; Yellow Paper SDIV (explicit special cases, sign by comparison, negation by bvneg)
(define-fun sdivSpec ((a Word) (b Word)) Word
  (ite (= b {w(0)}) {w(0)}
  (ite (and (= a {MIN256}) (= b {ONES256})) {MIN256}
  (let ((q (udiv (specAbs a) (specAbs b))))
    (ite (xor (bvslt a {w(0)}) (bvslt b {w(0)})) (bvneg q) q)))))""",
        hyps=uf_axioms(
            "udiv",
            [("(absTwoComp top)", "(absTwoComp second)"), ("(specAbs top)", "(specAbs second)")],
            True,
        ),
        goal="(= (sdivFast top second) (sdivSpec top second))",
        sources=src(VERIFIED_OPS, "sdivFromUnsignedQuotient", "absTwoComp"),
        notes="""Axioms are instantiated at every udiv application (QF_UFBV, no quantifiers).
Dropping hypotheses only strengthens an unsat result, so the proof holds for
every function satisfying the two axioms, including floor division of naturals.""",
    )
)

theorem(
    Theorem(
        name="smod_branchless_equiv",
        claim=f"""For ALL 2^512 (top, second): Guillotine's branchless SMOD
  smodFromUnsignedRem(top, urem(absTwoComp(top), absTwoComp(second)))
equals the Yellow Paper SMOD:
  0                               if second = 0
  0                               if top = -2^255 and second = -1
  sgn(top) * (|top| mod |second|)  otherwise.
urem is UNINTERPRETED; the only facts used are urem(x,0)=0 and urem(x,1)=0.
The fast path contains no second==0 or MIN%-1 branch.""",
        logic="QF_UFBV",
        decls=f"""(declare-fun urem ((Word) (Word)) Word)
(declare-const top Word)
(declare-const second Word)
{ABS_TWO_COMP}
{SPEC_ABS}
; verified_ops.zig smodFromUnsignedRem
(define-fun smodFast ((top Word) (second Word)) Word
  (let ((r (urem (absTwoComp top) (absTwoComp second))))
  (let ((top_mask (bvsub {w(0)} (bvlshr top {w(255)}))))
    (bvsub (bvxor r top_mask) top_mask))))
; Yellow Paper SMOD
(define-fun smodSpec ((a Word) (b Word)) Word
  (ite (= b {w(0)}) {w(0)}
  (ite (and (= a {MIN256}) (= b {ONES256})) {w(0)}
  (let ((r (urem (specAbs a) (specAbs b))))
    (ite (bvslt a {w(0)}) (bvneg r) r)))))""",
        hyps=uf_axioms(
            "urem",
            [("(absTwoComp top)", "(absTwoComp second)"), ("(specAbs top)", "(specAbs second)")],
            False,
        ),
        goal="(= (smodFast top second) (smodSpec top second))",
        sources=src(VERIFIED_OPS, "smodFromUnsignedRem", "absTwoComp"),
    )
)

# ---------------------------------------------------------------------------
# SIGNEXTEND / SAR / BYTE / CLZ / EXP byte length
# ---------------------------------------------------------------------------

SIGNEXTEND_DEFS = f"""(declare-const ext Word)
(declare-const value Word)
; verified_ops.zig signextendRef
(define-fun signextendRef ((ext Word) (value Word)) Word
  (ite (bvuge ext {w(31)}) value
  (let ((byte_index ((_ extract 7 0) ext)))
  (let ((bit_index (bvadd (bvmul byte_index #x08) #x07)))
  (let ((sign_bit_mask (bvshl {w(1)} {zext("bit_index", 8, 256)})))
  (let ((is_negative (not (= (bvand value sign_bit_mask) {w(0)}))))
  (let ((value_mask (bvsub sign_bit_mask {w(1)})))
    (ite is_negative (bvor value (bvnot value_mask)) (bvand value value_mask)))))))))
; verified_ops.zig signextendFast
(define-fun signextendFast ((ext Word) (value Word)) Word
  (ite (bvuge ext {w(31)}) value
  (let ((byte_index ((_ extract 7 0) ext)))
  (let ((shift ((_ zero_extend 248) (bvsub #xf8 (bvshl byte_index #x03)))))
    (bvashr (bvshl value shift) shift)))))"""

theorem(
    Theorem(
        name="signextend_branchless_equiv",
        claim="For ALL 2^512 (ext, value): signextendFast(ext, value) = signextendRef(ext, value).",
        logic="QF_BV",
        decls=SIGNEXTEND_DEFS,
        hyps=[],
        goal="(= (signextendFast ext value) (signextendRef ext value))",
        sources=src(VERIFIED_OPS, "signextendRef", "signextendFast"),
        notes="All u8 arithmetic is 8-bit modular here; signextend_u8_no_overflow proves it never wraps.",
    )
)

theorem(
    Theorem(
        name="signextend_u8_no_overflow",
        claim="""For ALL ext < 31: the u8 operations in signextendRef (byte_index*8+7) and
signextendFast (248 - (byte_index<<3)) never wrap, and the @intCast(ext) to u8
in signextendRef is in range. So Zig safety checks never fire and modular
arithmetic in the equivalence proof equals integer arithmetic.""",
        logic="QF_BV",
        decls="(declare-const ext Word)",
        hyps=[("guarded branch: ext < 31", f"(bvult ext {w(31)})")],
        goal=f"""(let ((bi ((_ extract 7 0) ext)) (bi16 ((_ zero_extend 8) ((_ extract 7 0) ext))))
  (and (bvule ext {w(255)})
       (= ((_ zero_extend 8) (bvadd (bvmul bi #x08) #x07)) (bvadd (bvmul bi16 #x0008) #x0007))
       (= ((_ zero_extend 8) (bvshl bi #x03)) (bvshl bi16 #x0003))
       (bvule (bvshl bi #x03) #xf8)))""",
        sources=src(VERIFIED_OPS, "signextendRef", "signextendFast"),
    )
)


def signextend_yp_bits(ext: str, value: str) -> str:
    """Yellow Paper SIGNEXTEND, bit by bit (LSB index j): t = 8*ext+7 (ext < 31);
    bit j = value[t] if j > t else value[j]. Built as a 256-bit concat."""
    t = f"(bvadd (bvmul {ext} {w(8)}) {w(7)})"
    sign = f"((_ extract 0 0) (bvlshr {value} {t}))"
    bits = []
    for j in range(255, -1, -1):
        bits.append(f"(ite (bvugt {w(j)} t) sign ((_ extract {j} {j}) {value}))")
    body = "(concat " + " ".join(bits) + ")"
    return f"(ite (bvuge {ext} {w(31)}) {value} (let ((t {t})) (let ((sign {sign})) {body})))"


theorem(
    Theorem(
        name="signextend_ref_matches_yellow_paper",
        claim="""For ALL 2^512 (ext, value): signextendRef equals the Yellow Paper bitwise
definition: for b = 8*ext+7 with ext < 31, every bit above b copies bit b and every
bit at or below b is kept; ext >= 31 returns value unchanged.""",
        logic="QF_BV",
        decls=SIGNEXTEND_DEFS,
        hyps=[],
        goal=f"(= (signextendRef ext value) {signextend_yp_bits('ext', 'value')})",
        sources=src(VERIFIED_OPS, "signextendRef"),
    )
)

theorem(
    Theorem(
        name="sar_branchless_equiv",
        claim="For ALL 2^512 (shift, value): sarFast(shift, value) = sarRef(shift, value).",
        logic="QF_BV",
        decls=f"""(declare-const shift Word)
(declare-const value Word)
; verified_ops.zig sarRef
(define-fun sarRef ((shift Word) (value Word)) Word
  (ite (bvuge shift {w(256)})
       (ite (bvslt value {w(0)}) {ONES256} {w(0)})
       (bvashr value {zext("((_ extract 7 0) shift)", 8, 256)})))
; verified_ops.zig sarFast
(define-fun sarFast ((shift Word) (value Word)) Word
  (let ((shift_amt (ite (bvuge shift {w(255)}) #xff ((_ extract 7 0) shift))))
    (bvashr value ((_ zero_extend 248) shift_amt))))""",
        hyps=[],
        goal="(= (sarFast shift value) (sarRef shift value))",
        sources=src(VERIFIED_OPS, "sarRef", "sarFast"),
    )
)

BYTE_DEFS = f"""(declare-const index Word)
(declare-const value Word)
; verified_ops.zig byteRef
(define-fun byteRef ((index Word) (value Word)) Word
  (ite (bvuge index {w(32)}) {w(0)}
  (let ((shift_bits (bvmul (bvsub #x1f ((_ extract 7 0) index)) #x08)))
    (bvand (bvlshr value ((_ zero_extend 248) shift_bits)) {w(0xFF)}))))
; verified_ops.zig byteFast
(define-fun byteFast ((index Word) (value Word)) Word
  (ite (bvuge index {w(32)}) {w(0)}
  (let ((shift_bits (bvshl (bvsub #x1f ((_ extract 7 0) index)) #x03)))
    (bvand (bvlshr value ((_ zero_extend 248) shift_bits)) {w(0xFF)}))))"""

theorem(
    Theorem(
        name="byte_fast_equiv",
        claim="For ALL 2^512 (index, value): byteFast(index, value) = byteRef(index, value).",
        logic="QF_BV",
        decls=BYTE_DEFS,
        hyps=[],
        goal="(= (byteFast index value) (byteRef index value))",
        sources=src(VERIFIED_OPS, "byteRef", "byteFast"),
    )
)


def byte_yp(index: str, value: str) -> str:
    """Yellow Paper BYTE: big-endian byte `index` of value (byte 0 = most significant), 0 if index >= 32."""
    out = w(0)
    for i in range(31, -1, -1):
        hi = 255 - 8 * i
        out = f"(ite (= {index} {w(i)}) ((_ zero_extend 248) ((_ extract {hi} {hi - 7}) {value})) {out})"
    return out


theorem(
    Theorem(
        name="byte_ref_matches_yellow_paper",
        claim="""For ALL 2^512 (index, value): byteRef equals the Yellow Paper BYTE, which
selects big-endian byte `index` (byte 0 = bits 255..248) and returns 0 for index >= 32.""",
        logic="QF_BV",
        decls=BYTE_DEFS,
        hyps=[],
        goal=f"(= (byteRef index value) {byte_yp('index', 'value')})",
        sources=src(VERIFIED_OPS, "byteRef"),
    )
)

CLZ_DEFS = f"""(declare-const value Word)
; Zig @clz(u256) lowers to llvm.ctlz.i256(x, i1 false): zero input is DEFINED as 256.
; Modeled independently as the Hacker's Delight branchless binary search.
{clz_binary_search_fun("zigClz")}
; verified_ops.zig clzFast = @clz(value)
(define-fun clzFast ((value Word)) Word (zigClz value))
; verified_ops.zig clzRef, with EIP-7939 CLZ as a highest-set-bit priority chain
(define-fun clzRef ((value Word)) Word
  (ite (= value {w(0)}) {w(256)}
    {clz_chain("value")}))"""

theorem(
    Theorem(
        name="clz_fast_equiv",
        claim="""For ALL 2^256 values: clzFast(value) = clzRef(value), where clzRef is EIP-7939
(256 for zero, else 255 - floor(log2 value)) and clzFast is the zero-defined @clz.""",
        logic="QF_BV",
        decls=CLZ_DEFS,
        hyps=[],
        goal="(= (clzFast value) (clzRef value))",
        sources=src(VERIFIED_OPS, "clzRef", "clzFast"),
    )
)


def exp_ref_unrolled(var: str) -> str:
    """expGasByteLenRef: `while (temp > 0) : (temp >>= 8) byte_size += 1;` After k iterations
    temp = exp >> 8k, and the loop stops for good once temp = 0 (exp >> 256 = 0), so the
    count is the number of k in [0, 32) with exp >> 8k != 0."""
    terms = [f"(ite (= (bvlshr {var} {w(8 * k)}) {w(0)}) #x00000000 #x00000001)" for k in range(32)]
    out = terms[0]
    for t in terms[1:]:
        out = f"(bvadd {out}\n    {t})"
    return out


theorem(
    Theorem(
        name="exp_gas_bytes_equiv",
        claim="""For ALL 2^256 exponents: expGasByteLenFast(exp) = expGasByteLenRef(exp) as u32,
and the u32 subtraction 263 - @clz(exp) never underflows (Zig safety check never fires).""",
        logic="QF_BV",
        decls=f"""(declare-const exp Word)
{clz_binary_search_fun("zigClz")}
; verified_ops.zig expGasByteLenFast: (263 - @as(u32, @clz(exp))) >> 3
(define-fun expGasByteLenFast ((exp Word)) (_ BitVec 32)
  (bvlshr (bvsub #x00000107 ((_ extract 31 0) (zigClz exp))) #x00000003))
; verified_ops.zig expGasByteLenRef, loop unrolled 32 times
(define-fun expGasByteLenRef ((exp Word)) (_ BitVec 32)
  {exp_ref_unrolled("exp")})""",
        hyps=[],
        goal=f"""(and (= (expGasByteLenFast exp) (expGasByteLenRef exp))
     (bvule (zigClz exp) {w(263)}))""",
        sources=src(VERIFIED_OPS, "expGasByteLenRef", "expGasByteLenFast"),
    )
)

# ---------------------------------------------------------------------------
# Memory bounds, word count, alignment, gas
# ---------------------------------------------------------------------------

MEMORY_LIMIT = 0xFFFFFF  # src/frame/frame_config.zig default memory_limit


def memory_bounds_defs(limit_term: str) -> str:
    return f"""; verified_ops.zig checkMemoryBoundsRef
(define-fun checkMemoryBoundsRef ((offset Word) (size (_ BitVec 64)) (L (_ BitVec 64))) Bool
  (ite (bvugt offset {zext(bv(2**64 - 1, 64), 64, 256)}) false
  (let ((off_u ((_ extract 63 0) offset)))
  (let ((sum65 (bvadd ((_ zero_extend 1) off_u) ((_ zero_extend 1) size))))
  (ite (= ((_ extract 64 64) sum65) #b1) false
    (bvule ((_ extract 63 0) sum65) L))))))
; verified_ops.zig checkMemoryBoundsFast
(define-fun checkMemoryBoundsFast ((offset Word) (size (_ BitVec 64)) (L (_ BitVec 64))) Bool
  (ite (bvugt size L) false
    (bvule offset ((_ zero_extend 192) (bvsub L size)))))
(define-fun L () (_ BitVec 64) {limit_term})"""


for tname, size_term, desc in [
    ("memory_bounds_dyn_equiv", None, "ALL u64 sizes (dynamic-size ops: CALLDATACOPY, RETURN, ...)"),
    ("memory_bounds_word32_equiv", bv(32, 64), "size = 32 (MLOAD / MSTORE)"),
    ("memory_bounds_byte1_equiv", bv(1, 64), "size = 1 (MSTORE8)"),
]:
    decl = "(declare-const offset Word)\n"
    if size_term is None:
        decl += "(declare-const size (_ BitVec 64))\n"
        s = "size"
    else:
        s = size_term
    theorem(
        Theorem(
            name=tname,
            claim=f"""For ALL u256 offsets and {desc}, with memory_limit L = 0xFFFFFF:
checkMemoryBoundsFast(offset, size, L) = checkMemoryBoundsRef(offset, size, L).""",
            logic="QF_BV",
            decls=decl + memory_bounds_defs(bv(MEMORY_LIMIT, 64)),
            hyps=[],
            goal=f"(= (checkMemoryBoundsFast offset {s} L) (checkMemoryBoundsRef offset {s} L))",
            sources=src(VERIFIED_OPS, "checkMemoryBoundsRef", "checkMemoryBoundsFast"),
        )
    )

theorem(
    Theorem(
        name="memory_bounds_any_limit_equiv",
        claim="""For ALL u256 offsets, u64 sizes, AND u64 memory limits L:
checkMemoryBoundsFast = checkMemoryBoundsRef. The rewrite does not depend on the
default limit; any FrameConfig.memory_limit is covered.""",
        logic="QF_BV",
        decls="(declare-const offset Word)\n(declare-const size (_ BitVec 64))\n(declare-const limit (_ BitVec 64))\n"
        + memory_bounds_defs("limit"),
        hyps=[],
        goal="(= (checkMemoryBoundsFast offset size L) (checkMemoryBoundsRef offset size L))",
        sources=src(VERIFIED_OPS, "checkMemoryBoundsRef", "checkMemoryBoundsFast"),
    )
)

theorem(
    Theorem(
        name="memory_word_count_equiv",
        claim="""For ALL u32 byte sizes: memoryWordCountFast(b) = memoryWordCountRef(b) = ceil(b/32)
(u64 arithmetic; the reference holds on the full u32 domain, not only b <= 0xFFFFFF).""",
        logic="QF_BV",
        decls="""(declare-const byte_size (_ BitVec 32))
; verified_ops.zig memoryWordCountRef
(define-fun memoryWordCountRef ((byte_size (_ BitVec 32))) (_ BitVec 64)
  (let ((b ((_ zero_extend 32) byte_size)))
    (ite (= b #x0000000000000000) #x0000000000000000
      (bvadd (bvudiv (bvsub b #x0000000000000001) #x0000000000000020) #x0000000000000001))))
; verified_ops.zig memoryWordCountFast
(define-fun memoryWordCountFast ((byte_size (_ BitVec 32))) (_ BitVec 64)
  (bvlshr (bvadd ((_ zero_extend 32) byte_size) #x000000000000001f) #x0000000000000005))""",
        hyps=[],
        goal="""(let ((wc (memoryWordCountFast byte_size)) (b ((_ zero_extend 32) byte_size)))
  (and (= wc (memoryWordCountRef byte_size))
       (bvuge (bvmul wc #x0000000000000020) b)
       (bvult (bvsub (bvmul wc #x0000000000000020) b) #x0000000000000020)))""",
        sources=src(VERIFIED_OPS, "memoryWordCountRef", "memoryWordCountFast"),
    )
)

theorem(
    Theorem(
        name="memory_align_up_32_equiv",
        claim="""For ALL u32 n <= 0xFFFFFF: alignUp32(n) = (n + 31) & ~31 never overflows u32,
equals 32 * memoryWordCountRef(n), is a multiple of 32, is >= n, and is < n + 32.""",
        logic="QF_BV",
        decls="""(declare-const n (_ BitVec 32))
; verified_ops.zig alignUp32
(define-fun alignUp32 ((n (_ BitVec 32))) (_ BitVec 32)
  (bvand (bvadd n #x0000001f) (bvnot #x0000001f)))
(define-fun memoryWordCountRef ((byte_size (_ BitVec 32))) (_ BitVec 64)
  (let ((b ((_ zero_extend 32) byte_size)))
    (ite (= b #x0000000000000000) #x0000000000000000
      (bvadd (bvudiv (bvsub b #x0000000000000001) #x0000000000000020) #x0000000000000001))))""",
        hyps=[("domain: n <= 0xFFFFFF (memory_limit)", "(bvule n #x00ffffff)")],
        goal="""(let ((a (alignUp32 n)) (n64 ((_ zero_extend 32) n)))
  (and (= ((_ zero_extend 32) (bvadd n #x0000001f)) (bvadd n64 #x000000000000001f))
       (= ((_ zero_extend 32) a) (bvmul (memoryWordCountRef n) #x0000000000000020))
       (= (bvand a #x0000001f) #x00000000)
       (bvuge a n)
       (bvult (bvsub a n) #x00000020)))""",
        sources=src(VERIFIED_OPS, "alignUp32", "memoryWordCountRef"),
    )
)

theorem(
    Theorem(
        name="memory_gas_mono_and_no_overflow",
        claim="""For ALL words w1, w2 <= 524288 (memory_limit 0xFFFFFF = 16 MiB):
  (1) memoryGasCost(w) = 3w + floor(w^2/512) is computed exactly in u64 (no wrap),
  (2) memoryGasCost(w) <= 538443776,
  (3) memoryGasCost(524288) = 538443776 (the bound is tight),
  (4) w1 <= w2 implies memoryGasCost(w1) <= memoryGasCost(w2) (monotone).""",
        logic="QF_BV",
        decls="""; A u64 `words <= 524288 = 2^19` is exactly the zero extension of a 20-bit value.
(declare-const a1 (_ BitVec 20))
(declare-const a2 (_ BitVec 20))
(define-fun w1 () (_ BitVec 64) ((_ zero_extend 44) a1))
(define-fun w2 () (_ BitVec 64) ((_ zero_extend 44) a2))
; verified_ops.zig memoryGasCost (u64 wrapping model)
(define-fun memoryGasCost ((words (_ BitVec 64))) (_ BitVec 64)
  (bvadd (bvmul words #x0000000000000003) (bvlshr (bvmul words words) #x0000000000000009)))
; Exact integer cost in 128 bits
(define-fun exactCost ((words (_ BitVec 64))) (_ BitVec 128)
  (let ((x ((_ zero_extend 64) words)))
    (bvadd (bvmul x ((_ zero_extend 64) #x0000000000000003))
           (bvlshr (bvmul x x) ((_ zero_extend 64) #x0000000000000009)))))""",
        hyps=[
            ("domain: w1 <= 524288", "(bvule a1 #x80000)"),
            ("domain: w2 <= 524288", "(bvule a2 #x80000)"),
        ],
        goal="""(and (= ((_ zero_extend 64) (memoryGasCost w1)) (exactCost w1))
     (bvule (memoryGasCost w1) #x0000000020180000)
     (= (memoryGasCost #x0000000000080000) #x0000000020180000)
     (=> (bvule w1 w2) (bvule (memoryGasCost w1) (memoryGasCost w2))))""",
        sources=src(VERIFIED_OPS, "memoryGasCost"),
        notes="538443776 = 0x20180000 = 3*2^19 + 2^29.",
        # The 64-bit words*words product is hard for bit-blasting: Bitwuzla 0.11.0
        # needs ~540 s on nyc-01 and Z3 5.3.3 exceeds 60 s.
        timeout=1800,
    )
)

# ---------------------------------------------------------------------------
# Basic-block stack guard and dense jump bounds
# ---------------------------------------------------------------------------

GUARD_DEFS = """(declare-const size (_ BitVec 32))
(declare-const min_stack (_ BitVec 16))
(declare-const max_stack (_ BitVec 16))
; BlockStackResult encoding: ok = 0, underflow = 1, overflow = 2
(define-fun OK () (_ BitVec 2) #b00)
(define-fun UNDERFLOW () (_ BitVec 2) #b01)
(define-fun OVERFLOW () (_ BitVec 2) #b10)
; verified_ops.zig blockStackGuardRef
(define-fun blockStackGuardRef ((size (_ BitVec 32)) (min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 2)
  (ite (bvult size ((_ zero_extend 16) min_stack)) UNDERFLOW
  (ite (bvugt (bvadd ((_ zero_extend 32) size) ((_ zero_extend 48) max_stack)) ((_ zero_extend 32) cap)) OVERFLOW
    OK)))
; verified_ops.zig blockStackGuardFast
(define-fun blockStackGuardFast ((size (_ BitVec 32)) (min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 2)
  (let ((min_u ((_ zero_extend 16) min_stack)) (max_u ((_ zero_extend 16) max_stack)))
  (let ((needed (bvadd min_u max_u)))
  (ite (and (bvule needed cap) (bvule (bvsub size min_u) (bvsub cap needed))) OK
    (ite (bvult size min_u) UNDERFLOW OVERFLOW)))))"""

theorem(
    Theorem(
        name="block_stack_guard_equiv",
        claim="""For ALL u32 size, u16 min_stack, u16 max_stack, with stack_capacity = 1024:
blockStackGuardFast = blockStackGuardRef (ok / underflow / overflow all agree), and
min_u + max_u cannot wrap u32.""",
        logic="QF_BV",
        decls=GUARD_DEFS + "\n(define-fun CAP () (_ BitVec 32) #x00000400)",
        hyps=[],
        goal="""(and (= (blockStackGuardFast size min_stack max_stack CAP) (blockStackGuardRef size min_stack max_stack CAP))
     (bvuge (bvadd ((_ zero_extend 16) min_stack) ((_ zero_extend 16) max_stack)) ((_ zero_extend 16) min_stack)))""",
        sources=src(VERIFIED_OPS, "blockStackGuardRef", "blockStackGuardFast", "blockStackGuardRefCode", "blockStackGuardFastCode"),
    )
)

theorem(
    Theorem(
        name="block_stack_guard_any_capacity_equiv",
        claim="""For ALL u32 size, u16 min_stack, u16 max_stack, and ALL stack capacities
cap <= 2^31: blockStackGuardFast = blockStackGuardRef. Covers every FrameConfig.stack_size.""",
        logic="QF_BV",
        decls=GUARD_DEFS + "\n(declare-const cap (_ BitVec 32))",
        hyps=[("domain: cap <= 2^31", "(bvule cap #x80000000)")],
        goal="(= (blockStackGuardFast size min_stack max_stack cap) (blockStackGuardRef size min_stack max_stack cap))",
        sources=src(VERIFIED_OPS, "blockStackGuardRef", "blockStackGuardFast", "blockStackGuardRefCode", "blockStackGuardFastCode"),
    )
)

SPAN_DEFS = """
; verified_ops.zig blockEntrySpan (the @intCast to u16 is checked separately)
(define-fun spanNeeded ((min_stack (_ BitVec 16)) (max_stack (_ BitVec 16))) (_ BitVec 32)
  (bvadd ((_ zero_extend 16) min_stack) ((_ zero_extend 16) max_stack)))
(define-fun blockEntrySpan32 ((min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 32)
  (ite (bvugt (spanNeeded min_stack max_stack) cap) #x00000000
    (bvadd (bvsub cap (spanNeeded min_stack max_stack)) #x00000001)))
(define-fun blockEntrySpan ((min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 16)
  ((_ extract 15 0) (blockEntrySpan32 min_stack max_stack cap)))
; verified_ops.zig blockStackGuardSpanCode
(define-fun blockStackGuardSpan ((size (_ BitVec 32)) (min_stack (_ BitVec 16)) (span (_ BitVec 16))) (_ BitVec 2)
  (let ((min_u ((_ zero_extend 16) min_stack)))
  (ite (bvult (bvsub size min_u) ((_ zero_extend 16) span)) OK
    (ite (bvult size min_u) UNDERFLOW OVERFLOW))))"""

theorem(
    Theorem(
        name="block_stack_guard_span_equiv",
        claim="""For ALL u32 size, u16 min_stack, u16 max_stack, and ALL stack capacities
cap < 65535 (blockEntrySpan's comptime bound; FrameConfig.stack_size is a u12):
  blockStackGuardSpan(size, min_stack, blockEntrySpan(min_stack, max_stack, cap))
    = blockStackGuardRef(size, min_stack, max_stack, cap),
so the span JumpDestMetadata.init precomputes gives every block entry (checkBlock)
the proven guard's ok / underflow / overflow. Also: the u16 @intCast of the span
never truncates, and min_stack + max_stack cannot wrap u32.""",
        logic="QF_BV",
        decls=GUARD_DEFS + "\n(declare-const cap (_ BitVec 32))" + SPAN_DEFS,
        hyps=[("domain: cap < 65535 (comptime check in blockEntrySpan)", "(bvult cap #x0000FFFF)")],
        goal="""(and (= (blockStackGuardSpan size min_stack (blockEntrySpan min_stack max_stack cap))
        (blockStackGuardRef size min_stack max_stack cap))
     (bvule (blockEntrySpan32 min_stack max_stack cap) #x0000FFFF)
     (bvuge (spanNeeded min_stack max_stack) ((_ zero_extend 16) min_stack)))""",
        sources=src(VERIFIED_OPS, "blockStackGuardRefCode", "blockEntrySpan", "blockStackGuardSpanCode", "blockStackGuardSpan")
        + [
            SourceRef("src/preprocessor/dispatch_metadata.zig", "init"),
            SourceRef("src/instructions/handlers_jump.zig", "checkBlock"),
        ],
        notes="""The schedule stores min_stack and the span (JumpDestMetadata.init); the
handler's hot path is one wrapping subtraction and one unsigned compare.""",
    )
)

for pc_bits in (8, 12, 16, 32):
    max_pc = (1 << pc_bits) - 1
    theorem(
        Theorem(
            name=f"dense_jump_bounds_equiv_u{pc_bits}",
            claim=f"""PcType = u{pc_bits}. For ALL u256 dest and ALL u32 dense_len <= maxInt(u{pc_bits}) + 1:
denseJumpInBoundsFast(dest, dense_len) = denseJumpInBoundsRef(dest, dense_len, u{pc_bits}),
and the @intCast(dest) to u32 in the reference is in range when reached.""",
            logic="QF_BV",
            decls=f"""(declare-const dest Word)
(declare-const dense_len (_ BitVec 32))
(define-fun MAX_PC () Word {w(max_pc)})
; verified_ops.zig denseJumpInBoundsRef
(define-fun denseJumpInBoundsRef ((dest Word) (dense_len (_ BitVec 32))) Bool
  (ite (bvugt dest MAX_PC) false
    (bvult ((_ extract 31 0) dest) dense_len)))
; verified_ops.zig denseJumpInBoundsFast
(define-fun denseJumpInBoundsFast ((dest Word) (dense_len (_ BitVec 32))) Bool
  (bvult dest ((_ zero_extend 224) dense_len)))""",
            hyps=[
                (
                    f"precondition: dense_len <= maxInt(u{pc_bits}) + 1",
                    f"(bvule ((_ zero_extend 32) dense_len) {bv(max_pc + 1, 64)})",
                )
            ],
            goal="""(and (= (denseJumpInBoundsFast dest dense_len) (denseJumpInBoundsRef dest dense_len))
     (=> (bvule dest MAX_PC) (bvule dest #x00000000000000000000000000000000000000000000000000000000ffffffff)))""",
            sources=src(VERIFIED_OPS, "denseJumpInBoundsRef", "denseJumpInBoundsFast"),
        )
    )

# ---------------------------------------------------------------------------
# Fusions: symbolic stack execution, EVM sequence vs fused handler
# ---------------------------------------------------------------------------


class EvmStack:
    """Yellow Paper stack semantics. Index -1 is mu_s[0] (top)."""

    def __init__(self, items: List[str]):
        self.items = list(items)

    def push(self, v: str) -> None:
        self.items.append(v)

    def binop(self, op: str) -> None:
        a = self.items.pop()  # mu_s[0]
        b = self.items.pop()  # mu_s[1]
        self.items.append(f"({op} {a} {b})")  # mu'_s[0] = mu_s[0] op mu_s[1]

    def iszero(self) -> None:
        a = self.items.pop()
        self.items.append(f"(ite (= {a} {w(0)}) {w(1)} {w(0)})")

    def dup(self, n: int) -> None:
        self.items.append(self.items[-n])

    def swap(self, n: int) -> None:
        self.items[-1], self.items[-1 - n] = self.items[-1 - n], self.items[-1]

    def jumpi(self) -> Tuple[str, str]:
        dest = self.items.pop()  # mu_s[0]
        cond = self.items.pop()  # mu_s[1]
        return f"(not (= {cond} {w(0)}))", dest


class ZigStack:
    """src/stack/stack.zig unsafe API (index -1 is top)."""

    def __init__(self, items: List[str]):
        self.items = list(items)

    def pop_unsafe(self) -> str:
        return self.items.pop()

    def peek_unsafe(self) -> str:
        return self.items[-1]

    def set_top_unsafe(self, v: str) -> None:
        self.items[-1] = v

    def push_unsafe(self, v: str) -> None:
        self.items.append(v)

    def dup_n_unsafe(self, n: int) -> None:
        self.items.append(self.items[-n])  # stack_ptr[n - 1] is nth from top


def stack_vars(depth: int) -> Tuple[str, List[str]]:
    names = [f"s{i}" for i in range(depth)]  # s{depth-1} is the top
    return "\n".join(f"(declare-const {n} Word)" for n in names), names


def stack_goal(evm: List[str], fused: List[str]) -> Tuple[str, str]:
    if len(evm) != len(fused):
        return "false", f"stack depth mismatch: EVM {len(evm)} vs fused {len(fused)}"
    return conj([f"(= {a} {b})" for a, b in zip(evm, fused)]), ""


def fusion_theorem(
    name: str,
    seq: str,
    min_depth: int,
    evm_run: Callable[[EvmStack, str], None],
    fused_run: Callable[[ZigStack, str], None],
    sources: List[SourceRef],
    notes: str = "",
) -> None:
    depth = min_depth + 2  # two untouched words below prove the rest of the stack is preserved
    decls, items = stack_vars(depth)
    decls = "(declare-const v Word) ; PUSH immediate, any 256-bit value (inline and wide limb forms)\n" + decls
    e = EvmStack(items)
    evm_run(e, "v")
    f = ZigStack(items)
    fused_run(f, "v")
    goal, err = stack_goal(e.items, f.items)
    theorem(
        Theorem(
            name=name,
            claim=f"""For ALL 256-bit push values and ALL {depth}-word stacks (top {min_depth} consumed,
2 below preserved): executing `{seq}` under Yellow Paper semantics yields a stack
bit-for-bit equal to the fused handler's stack (same depth, every word equal).""",
            logic="QF_BV",
            decls=decls,
            hyps=[],
            goal=goal,
            sources=sources,
            notes=notes,
            structural_error=err,
        )
    )


PUSH_BINOP_FUSIONS = [
    # (name, opcode, SMT op, fused handlers (inline, wide operation, wide handler), handler expression builder, file)
    ("fusion_push_add_equiv", "ADD", "bvadd", ("push_add_inline", "pushAddWide", "wide"), lambda v, t: f"(bvadd {v} {t})", ARITH_SYN),
    ("fusion_push_sub_equiv", "SUB", "bvsub", ("push_sub_inline", "pushSubWide", "wide"), lambda v, t: f"(bvsub {v} {t})", ARITH_SYN),
    ("fusion_push_mul_equiv", "MUL", "bvmul", ("push_mul_inline", "pushMulWide", "wide"), lambda v, t: f"(bvmul {v} {t})", ARITH_SYN),
    ("fusion_push_and_equiv", "AND", "bvand", ("push_and_inline", "pushAndWide", "wide"), lambda v, t: f"(bvand {t} {v})", BITWISE_SYN),
    ("fusion_push_or_equiv", "OR", "bvor", ("push_or_inline", "pushOrWide", "wide"), lambda v, t: f"(bvor {t} {v})", BITWISE_SYN),
    ("fusion_push_xor_equiv", "XOR", "bvxor", ("push_xor_inline", "pushXorWide", "wide"), lambda v, t: f"(bvxor {t} {v})", BITWISE_SYN),
]

for _name, _op, _smt, _fns, _expr, _file in PUSH_BINOP_FUSIONS:

    def _evm(s: EvmStack, v: str, smt=_smt) -> None:
        s.push(v)
        s.binop(smt)

    def _fused(s: ZigStack, v: str, expr=_expr) -> None:
        top = s.peek_unsafe()
        s.set_top_unsafe(expr(v, top))

    fusion_theorem(
        _name,
        f"PUSH v; {_op}",
        1,
        _evm,
        _fused,
        src(_file, *_fns),
        notes="""Stack depth >= 1 is a precondition established by the basic-block stack guard
(PUSH then a binary op requires 1 incoming item); see block_stack_guard_equiv.""",
    )


def _evm_push_add_dup1(s: EvmStack, v: str) -> None:
    s.push(v)
    s.binop("bvadd")
    s.dup(1)


def _fused_push_add_dup1(s: ZigStack, v: str) -> None:
    s.push_unsafe(v)
    b = s.pop_unsafe()
    a = s.pop_unsafe()
    result = f"(bvadd {a} {b})"
    s.push_unsafe(result)
    s.push_unsafe(result)


fusion_theorem(
    "fusion_push_add_dup1_equiv", "PUSH v; ADD; DUP1", 1, _evm_push_add_dup1, _fused_push_add_dup1, src(ADV_SYN, "push_add_dup1", "push_add_dup1_inline", "pushAddDup1Wide")
)


# ISZERO; PUSH target; JUMPI  -> ISZERO_JUMPI
_decls, _items = stack_vars(3)
_e = EvmStack(_items)
_e.iszero()
_e.push("target")
_evm_taken, _evm_dest = _e.jumpi()
_f = ZigStack(_items)
_value = _f.pop_unsafe()
_fused_taken = f"(= {_value} {w(0)})"
_sgoal, _serr = stack_goal(_e.items, _f.items)
theorem(
    Theorem(
        name="fusion_iszero_push_jumpi_equiv",
        claim="""For ALL 256-bit jump targets, ALL 3-word stacks, and EVERY jumpdest table:
`ISZERO; PUSH target; JUMPI` (Yellow Paper) and the fused ISZERO_JUMPI handler agree on
  (a) the remaining stack (bit-for-bit, same depth),
  (b) the control outcome: fall through / jump / exceptional halt (InvalidJump),
  (c) the jump destination when the jump is taken.""",
        logic="QF_UFBV",
        decls=f"""(declare-const target Word)
{_decls}
; PcType = u16 (default max_bytecode_size 24576 <= 65535, enforced by FrameConfig.validate).
(define-fun MAX_PC () Word {w(0xFFFF)})
; jump_table.findJumpTarget(dest_pc: PcType) != null: uninterpreted, any jumpdest table.
(declare-fun isJumpdest ((_ BitVec 16)) Bool)
; Outcome encoding: 0 = fall through, 1 = jump, 2 = exceptional halt (InvalidJump)
(define-fun FALL () (_ BitVec 2) #b00)
(define-fun JUMP () (_ BitVec 2) #b01)
(define-fun HALT () (_ BitVec 2) #b10)
; Yellow Paper JUMPI validity: dest in D(code). Code length <= maxInt(PcType), so a valid
; dest is <= MAX_PC and is a jumpdest of the truncated PC.
(define-fun evmValidDest ((d Word)) Bool
  (and (bvule d MAX_PC) (isJumpdest ((_ extract 15 0) d))))
(define-fun evmOutcome () (_ BitVec 2)
  (ite {_evm_taken} (ite (evmValidDest {_evm_dest}) JUMP HALT) FALL))
; handlers_advanced_synthetic.zig iszero_jumpi
(define-fun fusedOutcome () (_ BitVec 2)
  (ite {_fused_taken}
       (ite (bvugt target MAX_PC) HALT
         (ite (isJumpdest ((_ extract 15 0) target)) JUMP HALT))
       FALL))""",
        hyps=[],
        goal=f"""(and (= evmOutcome fusedOutcome)
     (=> (= evmOutcome JUMP) (= {_evm_dest} target))
     {_sgoal})""",
        sources=src(ADV_SYN, "iszero_jumpi"),
        structural_error=_serr,
    )
)

# Constant folding: PUSH1 a; PUSH1 b; {ADD,SUB,MUL} -> PUSH folded_value
_decls, _items = stack_vars(2)
_fold_goals = []
_fold_err = ""
for _op_smt, _fold in [
    ("bvadd", "(bvadd v1 v2)"),  # folded = first +% second
    ("bvsub", "(bvsub v2 v1)"),  # folded = second -% first
    ("bvmul", "(bvmul v1 v2)"),  # folded = first *% second
]:
    _e = EvmStack(_items)
    _e.push("v1")
    _e.push("v2")
    _e.binop(_op_smt)
    _f = ZigStack(_items)
    _f.push_unsafe(_fold)
    _g, _err = stack_goal(_e.items, _f.items)
    _fold_goals.append(_g)
    _fold_err = _fold_err or _err
theorem(
    Theorem(
        name="fusion_const_fold_add_sub_mul_equiv",
        claim="""For ALL PUSH1 immediates (value1, value2) and ALL 2-word stacks:
`PUSH1 value1; PUSH1 value2; OP` (Yellow Paper) leaves exactly the stack produced by
pushing bytecode_analyze.zig's folded_value, for OP in {ADD, SUB, MUL}.""",
        logic="QF_BV",
        decls=f"""(declare-const value1 (_ BitVec 8))
(declare-const value2 (_ BitVec 8))
(define-fun v1 () Word ((_ zero_extend 248) value1))
(define-fun v2 () Word ((_ zero_extend 248) value2))
{_decls}""",
        hyps=[],
        goal=conj(_fold_goals),
        sources=src(BYTECODE_ANALYZE, "constantFold"),
        notes="""Folder transcription (value1 = `first`, value2 = `second`, the top of the stack):
ADD -> first +% second; SUB -> second -% first (top minus second, LIFO order);
MUL -> first *% second (bytecode_analyze.zig constantFold).""",
        structural_error=_fold_err,
    )
)

# ---------------------------------------------------------------------------
# Superinstructions: address mask, immediate shifts, compare-and-branch, and the
# inline limbs of wide fused operands
# ---------------------------------------------------------------------------


def limb_decls(name: str) -> str:
    """Declare `name` as a Word and name its four 64-bit limbs, least significant first."""
    lines = [f"(declare-const {name} Word)"]
    for i in range(4):
        lines.append(f"(define-fun {name}{i} () (_ BitVec 64) ((_ extract {64 * i + 63} {64 * i}) {name}))")
    return "\n".join(lines)


def from_limbs(l0: str, l1: str, l2: str, l3: str) -> str:
    """handler_abi.zig fromLimbs: the Word whose limbs are l0 (least significant) .. l3."""
    return f"(concat {l3} {l2} {l1} {l0})"


# PUSH20 (2^160 - 1); AND -> AND_MASK160
ADDRESS_MASK = (1 << 160) - 1
_decls, _items = stack_vars(3)
_e = EvmStack(_items)
_e.push(w(ADDRESS_MASK))
_e.binop("bvand")
_f = ZigStack(_items)
_f.set_top_unsafe(from_limbs("m0", "m1", "m2", "m3"))
_sgoal, _serr = stack_goal(_e.items, _f.items)
theorem(
    Theorem(
        name="fusion_and_mask160_equiv",
        claim="""For ALL 3-word stacks: `PUSH20 0xff..ff; AND` (Yellow Paper, a 256-bit AND with
2^160 - 1) leaves a stack bit-for-bit equal to the one the AND_MASK160 handler builds
from the top item's four register limbs with maskAddressLimbs (limbs 0 and 1 pass
through, limb 2 keeps its low 32 bits, limb 3 is cleared). Same depth, the two words
below untouched.""",
        logic="QF_BV",
        decls=f"""{_decls}
; The top item as the handler receives it: t0..t3, least significant limb first.
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) {_items[-1]}))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) {_items[-1]}))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) {_items[-1]}))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) {_items[-1]}))
; fused_limb_ops.zig maskAddressLimbs: .{{ word[0], word[1], word[2] & 0xFFFF_FFFF, 0 }}
(define-fun m0 () (_ BitVec 64) t0)
(define-fun m1 () (_ BitVec 64) t1)
(define-fun m2 () (_ BitVec 64) (bvand t2 {bv(0xFFFFFFFF, 64)}))
(define-fun m3 () (_ BitVec 64) {bv(0, 64)})""",
        hyps=[],
        goal=_sgoal,
        sources=src(FUSED_LIMB_OPS, "maskAddressLimbs") + src(BITWISE_SYN, "and_mask160"),
        notes="""The schedule builder emits AND_MASK160 only for a pushed value equal to
Dispatch.address_mask = 2^160 - 1, whatever the PUSH width (dispatch.zig, `.push_and_fusion`).""",
        structural_error=_serr,
    )
)


def shift_limb_defs(left: bool) -> str:
    """fused_limb_ops.zig shlLimbs / shrLimbs over limbs x0..x3 and the 8-bit shift `s`."""
    head = f"""; bits = @truncate(shift) as u6, widened to the limb width; back = 63 - bits
(define-fun bits () (_ BitVec 64) ((_ zero_extend 58) ((_ extract 5 0) s)))
(define-fun back () (_ BitVec 64) (bvsub {bv(63, 64)} bits))
(define-fun whole () (_ BitVec 2) ((_ extract 7 6) s))
(define-fun z () (_ BitVec 64) {bv(0, 64)})"""
    if left:
        body = """; b_i = (word[i] << bits) | ((word[i - 1] >> 1) >> back)
(define-fun b0 () (_ BitVec 64) (bvshl x0 bits))
(define-fun b1 () (_ BitVec 64) (bvor (bvshl x1 bits) (bvlshr (bvlshr x0 #x0000000000000001) back)))
(define-fun b2 () (_ BitVec 64) (bvor (bvshl x2 bits) (bvlshr (bvlshr x1 #x0000000000000001) back)))
(define-fun b3 () (_ BitVec 64) (bvor (bvshl x3 bits) (bvlshr (bvlshr x2 #x0000000000000001) back)))
; switch (whole_limbs): 0 => b0 b1 b2 b3; 1 => 0 b0 b1 b2; 2 => 0 0 b0 b1; 3 => 0 0 0 b0
(define-fun r0 () (_ BitVec 64) (ite (= whole #b00) b0 z))
(define-fun r1 () (_ BitVec 64) (ite (= whole #b00) b1 (ite (= whole #b01) b0 z)))
(define-fun r2 () (_ BitVec 64) (ite (= whole #b00) b2 (ite (= whole #b01) b1 (ite (= whole #b10) b0 z))))
(define-fun r3 () (_ BitVec 64) (ite (= whole #b00) b3 (ite (= whole #b01) b2 (ite (= whole #b10) b1 b0))))"""
    else:
        body = """; b_i = (word[i] >> bits) | ((word[i + 1] << 1) << back)
(define-fun b0 () (_ BitVec 64) (bvor (bvlshr x0 bits) (bvshl (bvshl x1 #x0000000000000001) back)))
(define-fun b1 () (_ BitVec 64) (bvor (bvlshr x1 bits) (bvshl (bvshl x2 #x0000000000000001) back)))
(define-fun b2 () (_ BitVec 64) (bvor (bvlshr x2 bits) (bvshl (bvshl x3 #x0000000000000001) back)))
(define-fun b3 () (_ BitVec 64) (bvlshr x3 bits))
; switch (whole_limbs): 0 => b0 b1 b2 b3; 1 => b1 b2 b3 0; 2 => b2 b3 0 0; 3 => b3 0 0 0
(define-fun r0 () (_ BitVec 64) (ite (= whole #b00) b0 (ite (= whole #b01) b1 (ite (= whole #b10) b2 b3))))
(define-fun r1 () (_ BitVec 64) (ite (= whole #b00) b1 (ite (= whole #b01) b2 (ite (= whole #b10) b3 z))))
(define-fun r2 () (_ BitVec 64) (ite (= whole #b00) b2 (ite (= whole #b01) b3 z)))
(define-fun r3 () (_ BitVec 64) (ite (= whole #b00) b3 z))"""
    return head + "\n" + body


for _name, _opname, _left, _limb_fn, _handler in [
    ("fusion_push1_shl_equiv", "SHL", True, "shlLimbs", "push_shl_inline"),
    ("fusion_push1_shr_equiv", "SHR", False, "shrLimbs", "push_shr_inline"),
]:
    _decls, _items = stack_vars(3)
    _smt_shift = "bvshl" if _left else "bvlshr"
    # Yellow Paper SHL/SHR: mu_s[0] is the shift, mu_s[1] the value; a shift of 256 or more gives 0.
    _yp = f"(ite (bvuge shiftWord {w(256)}) {w(0)} ({_smt_shift} x shiftWord))"
    _evm_items = _items[:-1] + [_yp]
    _fused_items = _items[:-1] + [from_limbs("r0", "r1", "r2", "r3")]
    _sgoal, _serr = stack_goal(_evm_items, _fused_items)
    theorem(
        Theorem(
            name=_name,
            claim=f"""For ALL one-byte shift immediates (every PUSH0/PUSH1 value) and ALL 3-word stacks:
`PUSH1 shift; {_opname}` (Yellow Paper: 0 when shift >= 256, else the exact 256-bit shift)
leaves a stack bit-for-bit equal to the one the fused handler builds with {_limb_fn}, the
limb-wise shift over the top item's four register limbs. It also proves that a one-byte
immediate is below 256, so the handler never needs the `shift >= 256` case.""",
            logic="QF_BV",
            decls=f"""(declare-const s (_ BitVec 8)) ; the PUSH1 immediate; PUSH0 is s = 0
{_decls}
(define-fun x () Word {_items[-1]})
(define-fun x0 () (_ BitVec 64) ((_ extract 63 0) x))
(define-fun x1 () (_ BitVec 64) ((_ extract 127 64) x))
(define-fun x2 () (_ BitVec 64) ((_ extract 191 128) x))
(define-fun x3 () (_ BitVec 64) ((_ extract 255 192) x))
; The word PUSH1 puts on the stack.
(define-fun shiftWord () Word ((_ zero_extend 248) s))
{shift_limb_defs(_left)}""",
            hyps=[],
            goal=f"""(and (bvult shiftWord {w(256)})
     {_sgoal})""",
            sources=src(FUSED_LIMB_OPS, _limb_fn) + src(BITWISE_SYN, _handler) + src(DISPATCH, "handleShiftFusion") + src(BYTECODE, "fusesAfterPush"),
            notes="""bytecode.zig fusesAfterPush fuses a shift only after a PUSH with at most one
immediate byte, and dispatch.zig handleShiftFusion rejects a shift above 255, so `s`
ranges over exactly the values the handler can read from its inline metadata.""",
            structural_error=_serr,
        )
    )


LIMB_COMPARE_DEFS = f"""; fused_limb_ops.zig eqLimbs: the OR of the limb-wise XORs is zero.
(define-fun eqLimbs () Bool
  (= (bvor (bvor (bvxor a0 b0) (bvxor a1 b1)) (bvor (bvxor a2 b2) (bvxor a3 b3))) {bv(0, 64)}))
; fused_limb_ops.zig ltLimbs: the borrow out of the limb-wise subtraction top - second.
; Per limb: first = t - s (borrow when t < s); rest = first - borrow_in (borrow when
; first < borrow_in); borrow_out = either.
(define-fun borrowOut ((t (_ BitVec 64)) (s (_ BitVec 64)) (c Bool)) Bool
  (or (bvult t s) (bvult (bvsub t s) (ite c {bv(1, 64)} {bv(0, 64)}))))
(define-fun ltLimbs ((t0 (_ BitVec 64)) (t1 (_ BitVec 64)) (t2 (_ BitVec 64)) (t3 (_ BitVec 64))
                     (s0 (_ BitVec 64)) (s1 (_ BitVec 64)) (s2 (_ BitVec 64)) (s3 (_ BitVec 64))) Bool
  (borrowOut t3 s3 (borrowOut t2 s2 (borrowOut t1 s1 (borrowOut t0 s0 false)))))"""

for _name, _opname, _smt_cmp, _fused_cond in [
    ("fusion_eq_push_jumpi_equiv", "EQ", "=", "eqLimbs"),
    ("fusion_lt_push_jumpi_equiv", "LT", "bvult", "(ltLimbs a0 a1 a2 a3 b0 b1 b2 b3)"),
    # GT_JUMPI calls ltLimbs(second, top).
    ("fusion_gt_push_jumpi_equiv", "GT", "bvugt", "(ltLimbs b0 b1 b2 b3 a0 a1 a2 a3)"),
]:
    _decls, _items = stack_vars(4)
    _e = EvmStack(_items)
    _a = _e.items.pop()  # mu_s[0], the top
    _b = _e.items.pop()  # mu_s[1]
    _e.items.append(f"(ite ({_smt_cmp} {_a} {_b}) {w(1)} {w(0)})")
    _e.push("target")
    _evm_taken, _evm_dest = _e.jumpi()
    # The handler drops both operands: `rest = sp + 2`.
    _fused_stack = _items[:-2]
    _sgoal, _serr = stack_goal(_e.items, _fused_stack)
    if not _serr and len(_e.items) != len(_items) - 2:
        _serr = f"stack height delta is {len(_e.items) - len(_items)}, expected -2"
    theorem(
        Theorem(
            name=_name,
            claim=f"""For ALL 256-bit jump targets, ALL 4-word stacks, and EVERY jumpdest table:
`{_opname}; PUSH target; JUMPI` (Yellow Paper) and the fused {_opname}_JUMPI handler agree on
  (a) the branch condition: the limb-wise comparison over 64-bit limbs holds exactly
      when the 256-bit comparison does, which is exactly when the unfused JUMPI sees a
      non-zero condition word,
  (b) the control outcome: fall through / jump / exceptional halt (InvalidJump),
  (c) the jump destination when the jump is taken,
  (d) the remaining stack: two items fewer, the words below bit-for-bit unchanged.""",
            logic="QF_UFBV",
            decls=f"""(declare-const target Word)
{_decls}
; The top item (register limbs t0..t3) and the second item (sp[1]) as 64-bit limbs.
(define-fun a0 () (_ BitVec 64) ((_ extract 63 0) {_items[-1]}))
(define-fun a1 () (_ BitVec 64) ((_ extract 127 64) {_items[-1]}))
(define-fun a2 () (_ BitVec 64) ((_ extract 191 128) {_items[-1]}))
(define-fun a3 () (_ BitVec 64) ((_ extract 255 192) {_items[-1]}))
(define-fun b0 () (_ BitVec 64) ((_ extract 63 0) {_items[-2]}))
(define-fun b1 () (_ BitVec 64) ((_ extract 127 64) {_items[-2]}))
(define-fun b2 () (_ BitVec 64) ((_ extract 191 128) {_items[-2]}))
(define-fun b3 () (_ BitVec 64) ((_ extract 255 192) {_items[-2]}))
{LIMB_COMPARE_DEFS}
(define-fun fusedTaken () Bool {_fused_cond})
(define-fun evmTaken () Bool {_evm_taken})
; PcType = u16 (default max_bytecode_size 24576 <= 65535, enforced by FrameConfig.validate).
(define-fun MAX_PC () Word {w(0xFFFF)})
; jump_table.findJumpTarget(dest_pc: PcType) != null: uninterpreted, any jumpdest table.
(declare-fun isJumpdest ((_ BitVec 16)) Bool)
; Outcome encoding: 0 = fall through, 1 = jump, 2 = exceptional halt (InvalidJump)
(define-fun FALL () (_ BitVec 2) #b00)
(define-fun JUMP () (_ BitVec 2) #b01)
(define-fun HALT () (_ BitVec 2) #b10)
(define-fun evmValidDest ((d Word)) Bool
  (and (bvule d MAX_PC) (isJumpdest ((_ extract 15 0) d))))
(define-fun evmOutcome () (_ BitVec 2)
  (ite evmTaken (ite (evmValidDest {_evm_dest}) JUMP HALT) FALL))
; handlers_advanced_synthetic.zig compareJumpi with the target resolved by
; dispatch.zig handleStaticJumpFusion / resolveStaticJumps.
(define-fun fusedOutcome () (_ BitVec 2)
  (ite fusedTaken
       (ite (bvugt target MAX_PC) HALT
         (ite (isJumpdest ((_ extract 15 0) target)) JUMP HALT))
       FALL))""",
            hyps=[],
            goal=f"""(and (= fusedTaken ({_smt_cmp} {_items[-1]} {_items[-2]}))
     (= fusedTaken evmTaken)
     (= evmOutcome fusedOutcome)
     (=> (= evmOutcome JUMP) (= {_evm_dest} target))
     {_sgoal})""",
            sources=src(ADV_SYN, "compareJumpi") + src(FUSED_LIMB_OPS, "eqLimbs", "ltLimbs"),
            notes="""Stack depth >= 2 is a precondition established by the basic-block stack guard
(the comparison needs 2 incoming items); see block_stack_guard_equiv.""",
            structural_error=_serr,
        )
    )


# Wide fused operands: the schedule builder splits the value into limbs and the
# handler joins them again.
for _limbs in (2, 3, 4):
    _stored = [f"((_ extract {64 * i + 63} {64 * i}) v)" for i in range(_limbs)]
    _read = _stored + [bv(0, 64)] * (4 - _limbs)
    theorem(
        Theorem(
            name=f"fusion_wide_operand_limbs{_limbs}_roundtrip",
            claim=f"""For ALL 256-bit operands v that fit {_limbs} limbs (v < 2^{64 * _limbs}): the {_limbs} inline
64-bit limbs dispatch.zig appendLimbs stores (limb i = @truncate(v >> 64 i)), read back
by handler_abi.zig inlineOperand with the limbs that are not stored taken as zero, give
exactly v. So a PUSH_*_LIMBS{_limbs} handler computes on the pushed value, bit for bit.""",
            logic="QF_BV",
            decls=f"""(declare-const v Word)
; inlineOperand({_limbs}, cursor): parts[0..{_limbs}] from the schedule, the rest zero; fromLimbs.
(define-fun rebuilt () Word {from_limbs(*_read)})""",
            hyps=[(f"the builder picked {_limbs} limbs: nothing of v lies above them", f"(bvult v {w(1 << (64 * _limbs))})")] if _limbs < 4 else [],
            goal="(= rebuilt v)",
            sources=src(DISPATCH, "appendLimbs", "handleFusionOperation") + src(HANDLER_ABI, "inlineOperand"),
        )
    )

theorem(
    Theorem(
        name="fusion_operand_limb_count",
        claim="""For ALL 256-bit operands v: dispatch.zig operandLimbCount(v) = max(1, (bits + 63) / 64)
with bits = 256 - clz(v) is between 1 and 4, covers v (nothing of v lies above that many
limbs, the hypothesis of fusion_wide_operand_limbs*_roundtrip), and is minimal (with more
than one limb, the top stored limb is non-zero). It is 1 exactly when v fits 64 bits,
which is when the inline handler is chosen.""",
        logic="QF_BV",
        decls=f"""(declare-const v Word)
(define-fun clz () Word {clz_chain("v")})
(define-fun bits () Word (bvsub {w(256)} clz))
(define-fun raw () Word (bvudiv (bvadd bits {w(63)}) {w(64)}))
(define-fun count () Word (ite (bvult raw {w(1)}) {w(1)} raw))
; v >> (64 * n), written so that n = 4 gives 0 instead of an out-of-range shift.
(define-fun above ((n Word)) Word (bvlshr v (bvmul {w(64)} n)))""",
        hyps=[],
        goal=f"""(and (bvuge count {w(1)}) (bvule count {w(4)})
     (= (above count) {w(0)})
     (=> (bvugt count {w(1)}) (not (= (above (bvsub count {w(1)})) {w(0)})))
     (= (= count {w(1)}) (bvule v {w((1 << 64) - 1)})))""",
        sources=src(DISPATCH, "operandLimbCount", "getSyntheticOpcode"),
    )
)

theorem(
    Theorem(
        name="fusion_push_memory_wide_offset_out_of_bounds",
        claim="""For ALL fused memory offsets wider than 64 bits and ALL memory sizes a 64-bit
machine can hold: the unfused MLOAD, MSTORE and MSTORE8 never take their in-bounds fast
path (the offset is not inside memory, for a word or for a byte) and their general
handler takes the `offset > maxInt(usize)` exit, which returns OutOfBounds before any
dynamic gas is charged. PUSH_MEMORY_OUT_OF_BOUNDS returns the same OutOfBounds, so the
fused and unfused sequences end the frame identically.""",
        logic="QF_BV",
        decls=f"""(declare-const offset Word)
(declare-const memLen (_ BitVec 64)) ; current memory size in bytes (a usize)
(define-fun MAX_USIZE () Word {w((1 << 64) - 1)})
(define-fun len () Word ((_ zero_extend 192) memLen))
; memory.zig word_in_bounds: len >= 32 and offset <= len - 32
(define-fun wordInBounds () Bool (and (bvuge len {w(32)}) (bvule offset (bvsub len {w(32)}))))
; memory.zig byte_in_bounds: len > 0 and offset < len
(define-fun byteInBounds () Bool (and (bvugt len {w(0)}) (bvult offset len)))
; handlers_memory.zig mload_general / mstore_general / mstore8_general, first check
(define-fun generalOutOfBounds () Bool (bvugt offset MAX_USIZE))""",
        hyps=[("dispatch.zig handleMemoryFusion routes exactly these offsets to the shared handler", "(bvugt offset MAX_USIZE)")],
        goal="(and (not wordInBounds) (not byteInBounds) generalOutOfBounds)",
        sources=src(DISPATCH, "handleMemoryFusion")
        + src(MEMORY_SYN, "push_memory_out_of_bounds")
        + src(MEMORY_HANDLERS, "mload_general", "mstore_general", "mstore8_general"),
        notes="""usize is 64 bits on every target the register ABI supports (x86_64, aarch64). On a
32-bit target the inline handler still range-checks an offset between 2^32 and 2^64.""",
    )
)

# ---------------------------------------------------------------------------
# Overflow-safe gas charging, blob fee, program counter width, stack saturation
# ---------------------------------------------------------------------------


def charge_gas_defs(bits: int) -> str:
    """verified_ops.zig chargeGasChecked for GasType = i<bits>, as (is-some, value)."""
    narrow = "cost" if bits == 64 else f"((_ extract {bits - 1} 0) cost)"
    return f"""; verified_ops.zig chargeGasChecked(i{bits}, gas, cost): null unless gas >= 0 and cost <= gas
(define-fun chargeSome{bits} ((gas (_ BitVec {bits})) (cost (_ BitVec 64))) Bool
  (and (not (bvslt gas {bv(0, bits)}))
       (not (bvugt cost {zext('gas', bits, 64)}))))
; the narrowing `@as(i{bits}, @intCast(cost))` keeps the low {bits} bits
(define-fun chargeNarrow{bits} ((cost (_ BitVec 64))) (_ BitVec {bits}) {narrow})
(define-fun chargeValue{bits} ((gas (_ BitVec {bits})) (cost (_ BitVec 64))) (_ BitVec {bits})
  (bvsub gas (chargeNarrow{bits} cost)))"""


for _bits in (32, 64):
    theorem(
        Theorem(
            name=f"charge_gas_checked_i{_bits}",
            claim=f"""For ALL i{_bits} gas_remaining and ALL u64 cost, chargeGasChecked(i{_bits}, gas, cost):
  (1) returns a value  iff  gas >= 0 and cost <= gas as mathematical integers,
  (2) when it returns a value, `@intCast(cost)` to i{_bits} is lossless (cost <= maxInt(i{_bits})),
      so the narrowing can neither trap (Debug/ReleaseSafe) nor wrap (ReleaseFast),
  (3) the value is exactly gas - cost (128-bit integer arithmetic),
  (4) the value lies in [0, gas].
A cost wider than the gas type (maxInt(u64), 2^31 against i32) is always refused.""",
            logic="QF_BV",
            decls=f"""(declare-const gas (_ BitVec {_bits}))
(declare-const cost (_ BitVec 64))
{charge_gas_defs(_bits)}
; mathematical integers in 128-bit two's complement
(define-fun gasInt () (_ BitVec 128) ((_ sign_extend {128 - _bits}) gas))
(define-fun costInt () (_ BitVec 128) ((_ zero_extend 64) cost))""",
            hyps=[],
            goal=f"""(let ((some (chargeSome{_bits} gas cost)) (value (chargeValue{_bits} gas cost)))
  (and (= some (and (bvsge gasInt {bv(0, 128)}) (bvsle costInt gasInt)))
       (=> some (bvule cost {bv((1 << (_bits - 1)) - 1, 64)}))
       (=> some (= ((_ sign_extend {128 - _bits}) (chargeNarrow{_bits} cost)) costInt))
       (=> some (= ((_ sign_extend {128 - _bits}) value) (bvsub gasInt costInt)))
       (=> some (and (bvsge value {bv(0, _bits)}) (bvsle value gas)))))""",
            sources=src(VERIFIED_OPS, "chargeGasChecked"),
        )
    )

theorem(
    Theorem(
        name="saturating_gas_sum",
        claim="""For ALL u64 first, second: saturatingGasSum(first, second) = min(first + second, 2^64 - 1)
in 65-bit integer arithmetic (it never wraps), and whenever the exact sum reaches
2^64 - 1 the result is refused by chargeGasChecked for EVERY i32 and EVERY i64
gas_remaining: a saturated composite cost always ends in out-of-gas.""",
        logic="QF_BV",
        decls=f"""(declare-const first (_ BitVec 64))
(declare-const second (_ BitVec 64))
(declare-const gas32 (_ BitVec 32))
(declare-const gas64 (_ BitVec 64))
; verified_ops.zig saturatingGasSum: first +| second (LLVM uadd.sat)
(define-fun saturatingGasSum ((a (_ BitVec 64)) (b (_ BitVec 64))) (_ BitVec 64)
  (let ((s (bvadd a b))) (ite (bvult s a) {bv((1 << 64) - 1, 64)} s)))
{charge_gas_defs(32)}
{charge_gas_defs(64)}
(define-fun exactSum () (_ BitVec 65) (bvadd ((_ zero_extend 1) first) ((_ zero_extend 1) second)))""",
        hyps=[],
        goal=f"""(let ((sum (saturatingGasSum first second)))
  (and (= ((_ zero_extend 1) sum)
          (ite (bvuge exactSum {bv((1 << 64) - 1, 65)}) {bv((1 << 64) - 1, 65)} exactSum))
       (=> (bvuge exactSum {bv((1 << 64) - 1, 65)})
           (and (not (chargeSome32 gas32 sum)) (not (chargeSome64 gas64 sum))))))""",
        sources=src(VERIFIED_OPS, "saturatingGasSum", "chargeGasChecked"),
    )
)

FRAME_CONFIG = "src/frame/frame_config.zig"
MAX_PRICED_MEMORY_WORDS = 134_217_727  # FrameConfig.max_priced_memory_words
MAX_PRICED_MEMORY_GAS = 3 * MAX_PRICED_MEMORY_WORDS + MAX_PRICED_MEMORY_WORDS**2 // 512
DEFAULT_MEMORY_LIMIT_GAS = 538_443_776  # memoryExpansionGas(0xFFFFFF)

MEMORY_EXPANSION_GAS_DEFS = f"""; frame_config.zig memoryExpansionGas: words = (bytes >> 5) + @intFromBool(bytes & 31 != 0)
(define-fun expansionWords ((bytes (_ BitVec 64))) (_ BitVec 64)
  (bvadd (bvlshr bytes {bv(5, 64)})
         (ite (distinct (bvand bytes {bv(31, 64)}) {bv(0, 64)}) {bv(1, 64)} {bv(0, 64)})))
; verified_ops.zig memoryGasCost (u64 wrapping model)
(define-fun memoryGasCost ((words (_ BitVec 64))) (_ BitVec 64)
  (bvadd (bvmul words {bv(3, 64)}) (bvlshr (bvmul words words) {bv(9, 64)})))
(define-fun memoryExpansionGas ((bytes (_ BitVec 64))) (_ BitVec 64)
  (let ((words (expansionWords bytes)))
    (ite (bvugt words {bv(MAX_PRICED_MEMORY_WORDS, 64)}) {bv((1 << 64) - 1, 64)} (memoryGasCost words))))
; exact integer cost 3w + floor(w^2 / 512) in 128 bits
(define-fun exactCost ((words (_ BitVec 64))) (_ BitVec 128)
  (let ((x ((_ zero_extend 64) words)))
    (bvadd (bvmul x {bv(3, 128)}) (bvlshr (bvmul x x) {bv(9, 128)}))))"""

theorem(
    Theorem(
        name="memory_limit_gas_exact_and_bounded",
        claim=f"""For ALL memory limits FrameConfig.validate accepts (bytes <= maxInt(u32)),
memoryExpansionGas(bytes), the gas that fills a memory of that size:
  (1) prices words = ceil(bytes / 32) (exact in 65 bits), and words <= 2^27,
  (2) for words <= {MAX_PRICED_MEMORY_WORDS} is exactly 3w + floor(w^2 / 512): the u64 arithmetic
      of memoryGasCost does not wrap, and the result is at most {MAX_PRICED_MEMORY_GAS} < 2^63,
      so it is a value of an i64 GasType,
  (3) for more words is maxInt(u64), which no gas type holds,
  (4) for bytes <= 0xFFFFFF (the default limit) is at most {DEFAULT_MEMORY_LIMIT_GAS} < 2^31,
      a value of an i32 GasType as well, and reaches that bound at 0xFFFFFF.""",
        logic="QF_BV",
        decls=f"""(declare-const bytes (_ BitVec 64))
{MEMORY_EXPANSION_GAS_DEFS}
(define-fun words () (_ BitVec 64) (expansionWords bytes))
(define-fun gas () (_ BitVec 64) (memoryExpansionGas bytes))""",
        hyps=[("FrameConfig.memoryLimitIsAddressable: bytes <= maxInt(u32)", f"(bvule bytes {bv((1 << 32) - 1, 64)})")],
        goal=f"""(and (= (bvmul ((_ zero_extend 1) words) {bv(32, 65)})
        (bvadd ((_ zero_extend 1) bytes)
               (bvand (bvsub {bv(32, 65)} (bvand ((_ zero_extend 1) bytes) {bv(31, 65)})) {bv(31, 65)})))
     (bvule words {bv(1 << 27, 64)})
     (=> (bvule words {bv(MAX_PRICED_MEMORY_WORDS, 64)})
         (and (= ((_ zero_extend 64) gas) (exactCost words))
              (bvule gas {bv(MAX_PRICED_MEMORY_GAS, 64)})
              (bvule gas {bv((1 << 63) - 1, 64)})))
     (=> (bvugt words {bv(MAX_PRICED_MEMORY_WORDS, 64)}) (= gas {bv((1 << 64) - 1, 64)}))
     (=> (bvule bytes {bv(MEMORY_LIMIT, 64)})
         (and (bvule gas {bv(DEFAULT_MEMORY_LIMIT_GAS, 64)}) (bvule gas {bv((1 << 31) - 1, 64)})))
     (= (memoryExpansionGas {bv(MEMORY_LIMIT, 64)}) {bv(DEFAULT_MEMORY_LIMIT_GAS, 64)}))""",
        sources=src(FRAME_CONFIG, "memoryLimitIsAddressable", "memoryExpansionGas") + src(VERIFIED_OPS, "memoryGasCost"),
        notes=f"""{MAX_PRICED_MEMORY_GAS} = 3 * (2^27 - 1) + floor((2^27 - 1)^2 / 512).
Z3 5.3.3 does not finish the 128-bit products within 60 s; Bitwuzla 0.11.0 answers in under 1 s.""",
    )
)

for _bits in (32, 64):
    theorem(
        Theorem(
            name=f"memory_limit_gas_fits_or_refused_i{_bits}",
            claim=f"""For GasType = i{_bits} and ALL u64 costs, in particular memoryExpansionGas(memory_limit)
of every memory limit, with fits = memoryLimitGasFits and refused = memoryLimitGasIsRefused:
  (1) refused = not fits: exactly one holds, so FrameConfig.validate, which rejects a
      configuration only when neither holds, rejects none for the width of its gas type,
  (2) when the cost does not fit, chargeGasChecked refuses it for EVERY gas_remaining, not
      only for maxInt(i{_bits}): the frame halts out of gas before memory reaches the limit,
  (3) when the cost fits and a frame pays it, the narrowing to i{_bits} is lossless and
      the gas left is exactly gas_remaining - cost, in [0, gas_remaining].""",
            logic="QF_BV",
            decls=f"""(declare-const cost (_ BitVec 64))
(declare-const gas (_ BitVec {_bits}))
{charge_gas_defs(_bits)}
; frame_config.zig memoryLimitGasFits: cost <= maxInt(i{_bits})
(define-fun fits () Bool (bvule cost {bv((1 << (_bits - 1)) - 1, 64)}))
; frame_config.zig memoryLimitGasIsRefused: chargeGasChecked(Gas, maxInt(Gas), cost) == null
(define-fun refused () Bool (not (chargeSome{_bits} {bv((1 << (_bits - 1)) - 1, _bits)} cost)))
(define-fun gasInt () (_ BitVec 128) ((_ sign_extend {128 - _bits}) gas))
(define-fun costInt () (_ BitVec 128) ((_ zero_extend 64) cost))""",
            hyps=[],
            goal=f"""(let ((some (chargeSome{_bits} gas cost)) (value (chargeValue{_bits} gas cost)))
  (and (= refused (not fits))
       (=> (not fits) (not some))
       (=> (and fits some)
           (and (= ((_ sign_extend {128 - _bits}) (chargeNarrow{_bits} cost)) costInt)
                (= ((_ sign_extend {128 - _bits}) value) (bvsub gasInt costInt))
                (bvsge value {bv(0, _bits)})
                (bvsle value gas)))))""",
            sources=src(FRAME_CONFIG, "memoryLimitGasFits", "memoryLimitGasIsRefused")
            + src(VERIFIED_OPS, "chargeGasChecked"),
        )
    )

theorem(
    Theorem(
        name="checked_blob_gas_cost",
        claim="""For ALL u64 blob_gas and ALL u256 fee_per_blob_gas, checkedBlobGasCost:
  (1) returns a value  iff  blob_gas * fee_per_blob_gas < 2^256 (exact 320-bit product),
  (2) the value is exactly that product (never clamped to 2^256 - 1),
  (3) blob_gas = 0 or fee = 0 always yields 0, and blob_gas = 1 yields the fee.
An overflowing EIP-4844 blob fee is rejected, not saturated.""",
        logic="QF_BV",
        decls=f"""(declare-const blob_gas (_ BitVec 64))
(declare-const fee Word)
; verified_ops.zig checkedBlobGasCost: @mulWithOverflow(@as(u256, blob_gas), fee)
; LLVM umul.with.overflow.i256: low 256 bits, and a flag set iff the 512-bit product has a high half.
(define-fun wide512 () (_ BitVec 512)
  (bvmul ((_ zero_extend 448) blob_gas) ((_ zero_extend 256) fee)))
(define-fun blobSome () Bool (= ((_ extract 511 256) wide512) {w(0)}))
(define-fun blobValue () Word (bvmul ((_ zero_extend 192) blob_gas) fee))
; exact product: a u64 times a u256 is below 2^320
(define-fun exact320 () (_ BitVec 320)
  (bvmul ((_ zero_extend 256) blob_gas) ((_ zero_extend 64) fee)))""",
        hyps=[],
        goal=f"""(and (= blobSome (= ((_ extract 319 256) exact320) {bv(0, 64)}))
     (=> blobSome (= ((_ zero_extend 64) blobValue) exact320))
     (=> (or (= blob_gas {bv(0, 64)}) (= fee {w(0)})) (and blobSome (= blobValue {w(0)})))
     (=> (= blob_gas {bv(1, 64)}) (and blobSome (= blobValue fee))))""",
        sources=src(VERIFIED_OPS, "checkedBlobGasCost"),
    )
)

theorem(
    Theorem(
        name="pc_type_width_bits",
        claim="""For ALL u32 max_code and both values of unbounded_initcode, W = pcTypeWidthBits(...):
  (1) W is one of 8, 12, 16, 32, and unbounded_initcode forces W = 32,
  (2) max_code + 33 is computed without wrapping (u64 sum = 65-bit sum),
  (3) W < 32 implies max_code + 33 <= 2^W - 1: every offset the analyzer addresses,
      including the PUSH32 lookahead and the one-past-the-end offset, fits the type,
  (4) W is minimal when bounded: W = 12 implies max_code + 33 > 255, W = 16 implies > 4095,
      W = 32 implies > 65535,
  (5) boundaries: 222 -> 8, 223 -> 12, 255 -> 12, 65502 -> 16, 65503 -> 32, 65535 -> 32.""",
        logic="QF_BV",
        decls=f"""(declare-const max_code (_ BitVec 32))
(declare-const unbounded Bool)
; verified_ops.zig pcTypeWidthBits
(define-fun needed ((m (_ BitVec 32))) (_ BitVec 64) (bvadd ((_ zero_extend 32) m) {bv(33, 64)}))
(define-fun pcTypeWidthBits ((m (_ BitVec 32)) (u Bool)) (_ BitVec 8)
  (ite u #x20
  (ite (bvule (needed m) {bv(255, 64)}) #x08
  (ite (bvule (needed m) {bv(4095, 64)}) #x0c
  (ite (bvule (needed m) {bv(65535, 64)}) #x10 #x20)))))
(define-fun W () (_ BitVec 8) (pcTypeWidthBits max_code unbounded))
; largest value of an unsigned W-bit integer, in 64 bits
(define-fun pcMax () (_ BitVec 64) (bvsub (bvshl {bv(1, 64)} ((_ zero_extend 56) W)) {bv(1, 64)}))
(define-fun exactNeeded () (_ BitVec 65) (bvadd ((_ zero_extend 33) max_code) {bv(33, 65)}))""",
        hyps=[],
        goal=f"""(and (or (= W #x08) (= W #x0c) (= W #x10) (= W #x20))
     (=> unbounded (= W #x20))
     (= ((_ zero_extend 1) (needed max_code)) exactNeeded)
     (=> (not (= W #x20)) (bvule exactNeeded ((_ zero_extend 1) pcMax)))
     (=> (and (not unbounded) (= W #x0c)) (bvugt exactNeeded {bv(255, 65)}))
     (=> (and (not unbounded) (= W #x10)) (bvugt exactNeeded {bv(4095, 65)}))
     (=> (and (not unbounded) (= W #x20)) (bvugt exactNeeded {bv(65535, 65)}))
     (= (pcTypeWidthBits {bv(222, 32)} false) #x08)
     (= (pcTypeWidthBits {bv(223, 32)} false) #x0c)
     (= (pcTypeWidthBits {bv(255, 32)} false) #x0c)
     (= (pcTypeWidthBits {bv(65502, 32)} false) #x10)
     (= (pcTypeWidthBits {bv(65503, 32)} false) #x20)
     (= (pcTypeWidthBits {bv(65535, 32)} false) #x20))""",
        sources=src(VERIFIED_OPS, "pcTypeWidthBits"),
    )
)

theorem(
    Theorem(
        name="code_fits_pc",
        claim="""For ALL u64 code_len and ALL u64 pc_max:
  codeFitsPc(code_len, pc_max)  iff  code_len + 33 <= pc_max   (65-bit integer arithmetic).
The subtraction pc_max - 33 is taken only when pc_max >= 33, so it never wraps, and the
check never computes code_len + 33 (which wraps for lengths near 2^64).""",
        logic="QF_BV",
        decls=f"""(declare-const code_len (_ BitVec 64))
(declare-const pc_max (_ BitVec 64))
; verified_ops.zig codeFitsPc
(define-fun codeFitsPc ((n (_ BitVec 64)) (m (_ BitVec 64))) Bool
  (ite (bvult m {bv(33, 64)}) false (bvule n (bvsub m {bv(33, 64)}))))""",
        hyps=[],
        goal=f"""(and (= (codeFitsPc code_len pc_max)
        (bvule (bvadd ((_ zero_extend 1) code_len) {bv(33, 65)}) ((_ zero_extend 1) pc_max)))
     (=> (not (bvult pc_max {bv(33, 64)}))
         (= ((_ zero_extend 1) (bvsub pc_max {bv(33, 64)})) (bvsub ((_ zero_extend 1) pc_max) {bv(33, 65)}))))""",
        sources=src(VERIFIED_OPS, "codeFitsPc"),
    )
)

SAT_STACK_DEFS = f"""; verified_ops.zig saturatingMinStackU16: needed = @intCast(-@as(i64, min_stack)) as u32
(define-fun minNeeded64 ((m (_ BitVec 32))) (_ BitVec 64) (bvneg ((_ sign_extend 32) m)))
(define-fun saturatingMinStackU16 ((m (_ BitVec 32))) (_ BitVec 16)
  (ite (bvsge m {bv(0, 32)}) #x0000
    (let ((needed ((_ extract 31 0) (minNeeded64 m))))
      ((_ extract 15 0) (ite (bvult needed {bv(65535, 32)}) needed {bv(65535, 32)})))))
; verified_ops.zig saturatingMaxStackU16: headroom = @intCast(max_stack) as u32
(define-fun saturatingMaxStackU16 ((m (_ BitVec 32))) (_ BitVec 16)
  (ite (bvsle m {bv(0, 32)}) #x0000
    ((_ extract 15 0) (ite (bvult m {bv(65535, 32)}) m {bv(65535, 32)}))))
; specification: clamp a 64-bit signed integer into [0, 65535]
(define-fun clampU16 ((x (_ BitVec 64))) (_ BitVec 64)
  (ite (bvslt x {bv(0, 64)}) {bv(0, 64)} (ite (bvsgt x {bv(65535, 64)}) {bv(65535, 64)} x)))"""

theorem(
    Theorem(
        name="saturating_min_stack_u16",
        claim="""For ALL i32 min_stack, minInt(i32) included:
  saturatingMinStackU16(min_stack) = min(max(-min_stack, 0), 65535)   (64-bit signed arithmetic),
and on the negative branch -@as(i64, min_stack) lies in [1, 2^31], so its `@intCast` to u32
is lossless and cannot trap. 10,923 LOG4 opcodes (min_stack = -65538) give 65535, not a panic.""",
        logic="QF_BV",
        decls="(declare-const min_stack (_ BitVec 32))\n" + SAT_STACK_DEFS,
        hyps=[],
        goal=f"""(and (= ((_ zero_extend 48) (saturatingMinStackU16 min_stack))
        (clampU16 (bvneg ((_ sign_extend 32) min_stack))))
     (=> (bvslt min_stack {bv(0, 32)})
         (and (bvsge (minNeeded64 min_stack) {bv(1, 64)})
              (bvsle (minNeeded64 min_stack) {bv(1 << 31, 64)})
              (= ((_ zero_extend 32) ((_ extract 31 0) (minNeeded64 min_stack))) (minNeeded64 min_stack))))
     (= (saturatingMinStackU16 {bv(-65538, 32)}) #xffff)
     (= (saturatingMinStackU16 {bv(-(1 << 31), 32)}) #xffff))""",
        sources=src(VERIFIED_OPS, "saturatingMinStackU16"),
    )
)

theorem(
    Theorem(
        name="saturating_max_stack_u16",
        claim="""For ALL i32 max_stack:
  saturatingMaxStackU16(max_stack) = min(max(max_stack, 0), 65535)   (64-bit signed arithmetic).
The `@intCast` to u32 is taken only for max_stack > 0, where it is lossless.""",
        logic="QF_BV",
        decls="(declare-const max_stack (_ BitVec 32))\n" + SAT_STACK_DEFS,
        hyps=[],
        goal="""(= ((_ zero_extend 48) (saturatingMaxStackU16 max_stack))
   (clampU16 ((_ sign_extend 32) max_stack)))""",
        sources=src(VERIFIED_OPS, "saturatingMaxStackU16"),
    )
)

theorem(
    Theorem(
        name="stack_effect_step",
        claim="""For ALL i32 height and ALL u8 inputs, outputs, stackEffectStep(height, inputs, outputs):
  low  = clamp_i32(height - inputs)
  high = clamp_i32(low + outputs)
in 64-bit signed integer arithmetic, where clamp_i32 saturates into [minInt(i32), maxInt(i32)].
No step can overflow i32, however long the block is. When neither saturates,
high = height - inputs + outputs exactly.""",
        logic="QF_BV",
        decls=f"""(declare-const height (_ BitVec 32))
(declare-const inputs (_ BitVec 8))
(declare-const outputs (_ BitVec 8))
; verified_ops.zig stackEffectStep: low = height -| inputs (LLVM ssub.sat), high = low +| outputs (sadd.sat).
; Both operands are non-negative, so the subtraction can only underflow and the addition only overflow.
(define-fun stepLow ((h (_ BitVec 32)) (i (_ BitVec 8))) (_ BitVec 32)
  (let ((d (bvsub h ((_ zero_extend 24) i))))
    (ite (and (bvslt h {bv(0, 32)}) (bvsge d {bv(0, 32)})) {bv(1 << 31, 32)} d)))
(define-fun stepHigh ((l (_ BitVec 32)) (o (_ BitVec 8))) (_ BitVec 32)
  (let ((s (bvadd l ((_ zero_extend 24) o))))
    (ite (and (bvsge l {bv(0, 32)}) (bvslt s {bv(0, 32)})) {bv((1 << 31) - 1, 32)} s)))
(define-fun clampI32 ((x (_ BitVec 64))) (_ BitVec 64)
  (ite (bvslt x {bv(-(1 << 31), 64)}) {bv(-(1 << 31), 64)}
  (ite (bvsgt x {bv((1 << 31) - 1, 64)}) {bv((1 << 31) - 1, 64)} x)))
(define-fun low () (_ BitVec 32) (stepLow height inputs))
(define-fun high () (_ BitVec 32) (stepHigh low outputs))
(define-fun exactLow () (_ BitVec 64) (bvsub ((_ sign_extend 32) height) ((_ zero_extend 56) inputs)))
(define-fun exactHigh () (_ BitVec 64) (bvadd exactLow ((_ zero_extend 56) outputs)))""",
        hyps=[],
        goal="""(and (= ((_ sign_extend 32) low) (clampI32 exactLow))
     (= ((_ sign_extend 32) high) (clampI32 (bvadd ((_ sign_extend 32) low) ((_ zero_extend 56) outputs))))
     (=> (and (= (clampI32 exactLow) exactLow) (= (clampI32 exactHigh) exactHigh))
         (= ((_ sign_extend 32) high) exactHigh)))""",
        sources=src(VERIFIED_OPS, "stackEffectStep"),
    )
)


# ---------------------------------------------------------------------------
# MULMOD: one 512-bit reduction instead of three (QF_NIA, mathematical integers)
# ---------------------------------------------------------------------------
#
# Bit-blasting a 512-bit multiply and three 256-bit divisions is out of reach for
# both solvers (the 8-bit version of the claim already times out). The claim is a
# statement about integers, so it is proved over integers: every Zig `x % m` with
# m > 0 is modeled by its Euclidean witnesses (x = q*m + r, 0 <= r < m, q >= 0),
# which determine r uniquely. The goals also bound every intermediate value, which
# is what makes the integer model equal to the Zig fixed-width code: no u512
# product wraps and the final `@intCast` to u256 cannot trap.

POW32 = 1 << 32
POW64 = 1 << 64
POW128 = 1 << 128
POW256 = 1 << 256
POW512 = 1 << 512


def euclid(x: str, m: str, q: str, r: str) -> str:
    """`r = x % m` for m > 0, as the Euclidean division it denotes."""
    return f"(and (= {x} (+ (* {q} {m}) {r})) (<= 0 {r}) (< {r} {m}) (<= 0 {q}))"


theorem(
    Theorem(
        name="mulmod_direct_equiv",
        claim="""For ALL u256 a, b and ALL u256 modulus > 0:
  mulmodDirect(a, b, modulus) == mulmodRef(a, b, modulus)
i.e. reducing the full 512-bit product a * b once gives the same remainder as
reducing a and b first, multiplying, and reducing again:
  (a * b) mod m == ((a mod m) * (b mod m)) mod m.
The same file proves the facts that make the integer model exact for the Zig code:
  (1) a * b <= (2^256 - 1)^2 < 2^512: the u512 product never wraps,
  (2) (a mod m) * (b mod m) < 2^512 likewise,
  (3) both results are < modulus <= 2^256 - 1, so the @intCast to u256 cannot trap,
  (4) modulus == 1 gives 0.
modulus == 0 returns 0 in both functions before any arithmetic (same first line).""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const a Int)
(declare-const b Int)
(declare-const m Int)
; verified_ops.zig mulmodRef: reduced_a = a % m; reduced_b = b % m; (reduced_a * reduced_b) % m
(declare-const qa Int)
(declare-const reduced_a Int)
(declare-const qb Int)
(declare-const reduced_b Int)
(declare-const q_ref Int)
(declare-const r_ref Int)
; verified_ops.zig mulmodDirect: (a * b) % m over the unreduced 512-bit product
(declare-const q_direct Int)
(declare-const r_direct Int)""",
        hyps=[
            ("a, b are u256 and modulus is a non-zero u256", f"(and (<= 0 a) (< a {POW256}) (<= 0 b) (< b {POW256}) (< 0 m) (< m {POW256}))"),
            ("reduced_a = a % m", euclid("a", "m", "qa", "reduced_a")),
            ("reduced_b = b % m", euclid("b", "m", "qb", "reduced_b")),
            ("r_ref = (reduced_a * reduced_b) % m", euclid("(* reduced_a reduced_b)", "m", "q_ref", "r_ref")),
            ("r_direct = (a * b) % m", euclid("(* a b)", "m", "q_direct", "r_direct")),
        ],
        goal=f"""(and (= r_direct r_ref)
     (<= (* a b) {(POW256 - 1) * (POW256 - 1)})
     (< (* a b) {POW512})
     (< (* reduced_a reduced_b) {POW512})
     (< r_direct {POW256})
     (< r_ref {POW256})
     (=> (= m 1) (= r_direct 0)))""",
        sources=src(VERIFIED_OPS, "mulmodDirect", "mulmodRef"),
        notes="""Solved by Z3 over the integers (Bitwuzla has no integer theory). The Euclidean
hypotheses are satisfiable for every a, b, m in range (see the vacuity file), so
the proof is not vacuous. `wide_arith.mulmod`, which the MULMOD handler runs, is
tied to mulmodDirect by differential tests and the arithmetic fuzz target.""",
    )
)

theorem(
    Theorem(
        name="mulmod_u64_fast_path_equiv",
        claim="""For ALL a, b < 2^64 and ALL 0 < modulus < 2^64 (the operands MULMOD's one-limb
path accepts): mulmodU64(a, b, modulus) == mulmodDirect(a, b, modulus), and
  (1) a * b < 2^128: the u128 product of the fast path never wraps,
  (2) the result is < 2^64, so the @intCast to u64 cannot trap.""",
        logic="QF_NIA",
        solver="z3",
        decls="""(declare-const a Int)
(declare-const b Int)
(declare-const m Int)
; verified_ops.zig mulmodU64: (a * b) % m over the 128-bit product
(declare-const q_narrow Int)
(declare-const r_narrow Int)
; verified_ops.zig mulmodDirect: (a * b) % m over the 512-bit product
(declare-const q_direct Int)
(declare-const r_direct Int)""",
        hyps=[
            ("a, b fit one limb and modulus is a non-zero limb", f"(and (<= 0 a) (< a {POW64}) (<= 0 b) (< b {POW64}) (< 0 m) (< m {POW64}))"),
            ("r_narrow = (a * b) % m", euclid("(* a b)", "m", "q_narrow", "r_narrow")),
            ("r_direct = (a * b) % m", euclid("(* a b)", "m", "q_direct", "r_direct")),
        ],
        goal=f"""(and (= r_narrow r_direct)
     (< (* a b) {POW128})
     (< r_narrow {POW64}))""",
        sources=src(VERIFIED_OPS, "mulmodU64", "mulmodDirect"),
        notes="""The two functions compute the same Euclidean remainder at different widths; the
content of the theorem is that the narrow width is wide enough (goal 1) and that
the remainder is unique. `mulmod_fits_u64_guard` proves the guard that selects
this path.""",
    )
)

theorem(
    Theorem(
        name="mulmod_fits_u64_guard",
        claim="""For ALL u256 a, b, modulus: mulmodFitsU64(a, b, modulus), computed as
((a | b | modulus) >> 64) == 0, holds exactly when a < 2^64 and b < 2^64 and
modulus < 2^64, and then truncating each operand to u64 loses nothing.""",
        logic="QF_BV",
        decls=f"""(declare-const a Word)
(declare-const b Word)
(declare-const m Word)
; verified_ops.zig mulmodFitsU64
(define-fun fits () Bool (= (bvlshr (bvor (bvor a b) m) {w(64)}) {w(0)}))
(define-fun narrow ((x Word)) Word ((_ zero_extend 192) ((_ extract 63 0) x)))""",
        hyps=[],
        goal=f"""(and (= fits (and (bvult a {w(POW64)}) (bvult b {w(POW64)}) (bvult m {w(POW64)})))
     (=> fits (and (= (narrow a) a) (= (narrow b) b) (= (narrow m) m))))""",
        sources=src(VERIFIED_OPS, "mulmodFitsU64"),
    )
)

# ---------------------------------------------------------------------------
# PUSH+DIV with a one-limb dividend
# ---------------------------------------------------------------------------

theorem(
    Theorem(
        name="push_div_u64_fast_path_equiv",
        claim="""For ALL u64 dividend and ALL u256 divisor (2^320 inputs):
  pushDivU64(dividend, divisor) == pushDivRef(dividend, divisor)
i.e. the fused PUSH+DIV fast path equals full 256-bit EVM division dividend / divisor
with x / 0 = 0. The fast path returns 0 for a divisor >= 2^64 or == 0 and otherwise
performs one 64-bit hardware divide. The result is < 2^64 and never exceeds the
dividend. The dividend is the pushed (top) operand, as DIV computes top / second.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const dividend Int)
(declare-const divisor Int)
; pushDivRef: @as(u256, dividend) / divisor  (full-width floor division, divisor != 0)
(declare-const q_ref Int)
(declare-const r_ref Int)
; pushDivU64: dividend / narrow  (64-bit hardware divide, 0 < divisor < 2^64)
(declare-const q_fast Int)
(declare-const r_fast Int)
(define-fun ref () Int (ite (= divisor 0) 0 q_ref))
(define-fun fast () Int (ite (>= divisor {POW64}) 0 (ite (= divisor 0) 0 q_fast)))""",
        hyps=[
            ("dividend is a u64 and divisor a u256", f"(and (<= 0 dividend) (< dividend {POW64}) (<= 0 divisor) (< divisor {POW256}))"),
            ("q_ref = dividend / divisor when divisor != 0", f"(=> (not (= divisor 0)) {euclid('dividend', 'divisor', 'q_ref', 'r_ref')})"),
            (
                "q_fast = dividend / divisor on the hardware-divide path",
                f"(=> (and (not (= divisor 0)) (< divisor {POW64})) {euclid('dividend', 'divisor', 'q_fast', 'r_fast')})",
            ),
        ],
        goal=f"""(and (= fast ref)
     (<= 0 fast)
     (< fast {POW64})
     (<= fast dividend))""",
        sources=src(VERIFIED_OPS, "pushDivU64", "pushDivRef"),
        notes="""Floor division is modeled by its Euclidean witnesses, which determine the
quotient uniquely. `push_div_u64_guard` proves that the handler's bit tests select
exactly these three cases and that the narrowed divisor equals the divisor.""",
    )
)

theorem(
    Theorem(
        name="push_div_u64_guard",
        claim="""For ALL u256 divisor: pushDivU64's tests partition the input as the integer
model of `push_div_u64_fast_path_equiv` assumes:
  (divisor >> 64) != 0            iff  divisor >= 2^64,
  and when divisor < 2^64 the truncated `narrow` equals divisor, so
  narrow == 0                     iff  divisor == 0.""",
        logic="QF_BV",
        decls=f"""(declare-const divisor Word)
(define-fun wide () Bool (not (= (bvlshr divisor {w(64)}) {w(0)})))
(define-fun narrow () (_ BitVec 64) ((_ extract 63 0) divisor))""",
        hyps=[],
        goal=f"""(and (= wide (bvuge divisor {w(POW64)}))
     (=> (not wide) (= ((_ zero_extend 192) narrow) divisor))
     (=> (not wide) (= (= narrow {bv(0, 64)}) (= divisor {w(0)}))))""",
        sources=src(VERIFIED_OPS, "pushDivU64"),
    )
)

# ---------------------------------------------------------------------------
# DispatchCache free-slot bitmap
# ---------------------------------------------------------------------------


def ctz64_fun(name: str) -> str:
    """`@ctz` of a 64-bit word as an if-chain from bit 0 up; 64 for a zero word."""
    body = bv(64, 8)
    for i in reversed(range(64)):
        body = f"(ite (= ((_ extract {i} {i}) x) #b1) {bv(i, 8)}\n    {body})"
    return f"(define-fun {name} ((x (_ BitVec 64))) (_ BitVec 8)\n    {body})"


theorem(
    Theorem(
        name="dispatch_cache_free_slot_bitmap",
        claim="""For ALL 64-bit bitmap words and ALL slot indexes (one word of DispatchCache's
free-slot bitmap; bit set = slot free):
  (1) slotBitmapLowest(word) is null iff word == 0; otherwise it names a set bit
      and every lower bit is clear (the LOWEST free slot),
  (2) slotBitmapTake clears exactly that slot's bit and slotBitmapRelease sets
      exactly it: every other bit of the word is unchanged,
  (3) take and release are inverse on the slot's bit: release(take(w, s), s) == w
      when s was free and take(release(w, s), s) == w when s was in use, so the
      free/in-use states of a slot are in bijection and no slot is lost or doubled,
  (4) a slot just taken is not returned again: lowest(take(w, lowest(w))) is null
      or a strictly higher slot.""",
        logic="QF_BV",
        decls=f"""(declare-const word (_ BitVec 64))
(declare-const slot (_ BitVec 64))
(declare-const other (_ BitVec 8))
; @ctz(word)
{ctz64_fun("ctz")}
; verified_ops.zig slotBitmapMask: 1 << @truncate(slot)  (shift amount = slot mod 64)
(define-fun mask ((s (_ BitVec 64))) (_ BitVec 64) (bvshl {bv(1, 64)} (bvand s {bv(63, 64)})))
; verified_ops.zig slotBitmapTake / slotBitmapRelease
(define-fun take ((x (_ BitVec 64)) (s (_ BitVec 64))) (_ BitVec 64) (bvand x (bvnot (mask s))))
(define-fun release ((x (_ BitVec 64)) (s (_ BitVec 64))) (_ BitVec 64) (bvor x (mask s)))
(define-fun bit ((x (_ BitVec 64)) (i (_ BitVec 8))) Bool
  (not (= (bvand x (bvshl {bv(1, 64)} ((_ zero_extend 56) i))) {bv(0, 64)})))
(define-fun lowest () (_ BitVec 64) ((_ zero_extend 56) (ctz word)))
(define-fun taken () (_ BitVec 64) (take word lowest))""",
        hyps=[("`other` is a bit index of the word", f"(bvult other {bv(64, 8)})")],
        goal=f"""(and
  ; (1) lowest free slot
  (= (= word {bv(0, 64)}) (= (ctz word) {bv(64, 8)}))
  (=> (not (= word {bv(0, 64)}))
      (and (bit word (ctz word))
           (=> (bvult other (ctz word)) (not (bit word other)))))
  ; (2) take and release change exactly one bit
  (=> (not (= ((_ zero_extend 56) other) (bvand slot {bv(63, 64)})))
      (and (= (bit (take word slot) other) (bit word other))
           (= (bit (release word slot) other) (bit word other))))
  (= (bvand (take word slot) (mask slot)) {bv(0, 64)})
  (= (bvand (release word slot) (mask slot)) (mask slot))
  ; (3) inverse on the slot's bit
  (=> (not (= (bvand word (mask slot)) {bv(0, 64)})) (= (release (take word slot) slot) word))
  (=> (= (bvand word (mask slot)) {bv(0, 64)}) (= (take (release word slot) slot) word))
  ; (4) a taken slot is not handed out again
  (=> (not (= word {bv(0, 64)}))
      (or (= taken {bv(0, 64)}) (bvugt (ctz taken) (ctz word)))))""",
        sources=src(VERIFIED_OPS, "slotBitmapMask", "slotBitmapLowest", "slotBitmapTake", "slotBitmapRelease"),
        notes="""The cache keeps one such word per 64 slots and searches the words in order, so
the lowest set bit of the first non-zero word is the lowest free slot overall.""",
    )
)

# ---------------------------------------------------------------------------
# Bounds and ordering helpers: jump table probe, checked DUPn/SWAPn, arena
# capacity, EIP-7685 request order
# ---------------------------------------------------------------------------

theorem(
    Theorem(
        name="jump_table_interpolation_index_bounds",
        claim="""For ALL u32 target_offset, len, pc_range with len != 0, pc_range != 0 and
target_offset < pc_range (the in-range branch of jumpTableInterpolationIndex,
which returns (target_offset * len) / pc_range computed in u64):
  (1) the product never wraps: target_offset * len <= (2^32 - 1)^2 < 2^64,
  (2) the quotient is an index of the table: 0 <= index < len,
  (3) the quotient fits u32, so it also fits a 32-bit `usize` after the divide.
Every other input takes a clamp branch, proved in
`jump_table_interpolation_index_clamp`.""",
        logic="QF_NIA",
        solver="z3",
        decls="""(declare-const target_offset Int)
(declare-const len Int)
(declare-const pc_range Int)
; verified_ops.zig jumpTableInterpolationIndex, in-range branch:
;   index = (target_offset * len) / pc_range, remainder `rest`
(declare-const index Int)
(declare-const rest Int)""",
        hyps=[
            ("target_offset, len, pc_range are u32", f"(and (<= 0 target_offset) (< target_offset {POW32}) (<= 0 len) (< len {POW32}) (<= 0 pc_range) (< pc_range {POW32}))"),
            ("the function did not take a clamp branch", "(and (not (= len 0)) (not (= pc_range 0)) (< target_offset pc_range))"),
            ("index = (target_offset * len) / pc_range", euclid("(* target_offset len)", "pc_range", "index", "rest")),
        ],
        goal=f"""(and (<= (* target_offset len) {(POW32 - 1) * (POW32 - 1)})
     (< (* target_offset len) {POW64})
     (<= 0 index)
     (< index len)
     (< index {POW32}))""",
        sources=src(VERIFIED_OPS, "jumpTableInterpolationIndex"),
        notes="""Solved by Z3 over the integers (Bitwuzla has no integer theory). The Euclidean
hypothesis is satisfiable for every in-range input (see the vacuity file).
Regression model: with a 32-bit `usize`, target_offset = len = 65536 gives the
product 2^32, which wraps to 0 and selects entry 0 instead of len / 2 for
pc_range = 131072. Claim (1) rules that out for the u64 product.""",
    )
)

theorem(
    Theorem(
        name="jump_table_interpolation_index_clamp",
        claim="""For ALL u32 target_offset, len, pc_range, the clamp branches of
jumpTableInterpolationIndex:
  (1) an empty table (len == 0) yields 0 (first line of the function),
  (2) an empty range (pc_range == 0) or a target at or past the range yields
      len - 1 for a non-empty table; `@as(u64, len) - 1` cannot wrap there,
  (3) in both cases the result is an index of a non-empty table: result < len,
  (4) the three branches are exhaustive and exclusive: every input takes exactly
      one of empty-table, clamp, or the in-range quotient.""",
        logic="QF_BV",
        decls=f"""(declare-const target_offset (_ BitVec 32))
(declare-const len (_ BitVec 32))
(declare-const pc_range (_ BitVec 32))
(define-fun l64 () (_ BitVec 64) ((_ zero_extend 32) len))
; verified_ops.zig jumpTableInterpolationIndex branch conditions, in source order
(define-fun emptyTable () Bool (= len {bv(0, 32)}))
(define-fun clamp () Bool (and (not emptyTable) (or (= pc_range {bv(0, 32)}) (bvuge target_offset pc_range))))
(define-fun quotient () Bool (and (not emptyTable) (not clamp)))
(define-fun last () (_ BitVec 64) (bvsub l64 {bv(1, 64)}))""",
        hyps=[],
        goal=f"""(and
  (=> clamp (and (bvult last l64) (= (bvadd last {bv(1, 64)}) l64)))
  (=> quotient (and (not (= pc_range {bv(0, 32)})) (bvult target_offset pc_range) (not (= len {bv(0, 32)}))))
  (or emptyTable clamp quotient)
  (not (and emptyTable clamp))
  (not (and emptyTable quotient))
  (not (and clamp quotient)))""",
        sources=src(VERIFIED_OPS, "jumpTableInterpolationIndex"),
    )
)

theorem(
    Theorem(
        name="stack_checked_dup_swap_index",
        claim="""For ALL u8 n and ALL 64-bit stack heights, the checked DUPn/SWAPn domain tests:
  checkedDupIndex(n, height):
    (1) is some  iff  1 <= n <= height,
    (2) when some, equals n - 1 over the integers (the subtraction never wraps)
        and is a slot of the stack: result < height,
  checkedSwapIndex(n, height):
    (3) is some  iff  n >= 1 and n + 1 <= height over the integers (SWAPn needs
        n + 1 items; the test never computes n + 1),
    (4) when some, equals n, is at least 1 (never the top itself) and is a slot
        of the stack: result < height.""",
        logic="QF_BV",
        decls=f"""(declare-const n (_ BitVec 8))
(declare-const height (_ BitVec 64))
(define-fun depth () (_ BitVec 64) ((_ zero_extend 56) n))
; verified_ops.zig checkedDupIndex
(define-fun dupSome () Bool (and (not (= n {bv(0, 8)})) (not (bvugt depth height))))
(define-fun dupValue () (_ BitVec 64) (bvsub depth {bv(1, 64)}))
; verified_ops.zig checkedSwapIndex
(define-fun swapSome () Bool (and (not (= n {bv(0, 8)})) (not (bvuge depth height))))
(define-fun swapValue () (_ BitVec 64) depth)
; exact integer views
(define-fun int ((x (_ BitVec 64))) (_ BitVec 72) ((_ zero_extend 8) x))""",
        hyps=[],
        goal=f"""(and
  ; (1)
  (= dupSome (and (bvuge n {bv(1, 8)}) (bvule (int depth) (int height))))
  ; (2)
  (=> dupSome (and (= (bvadd (int dupValue) {bv(1, 72)}) (int depth))
                   (bvult dupValue height)))
  ; (3)
  (= swapSome (and (bvuge n {bv(1, 8)}) (bvule (bvadd (int depth) {bv(1, 72)}) (int height))))
  ; (4)
  (=> swapSome (and (= swapValue depth)
                    (bvuge swapValue {bv(1, 64)})
                    (bvult swapValue height))))""",
        sources=src(VERIFIED_OPS, "checkedDupIndex", "checkedSwapIndex"),
        notes="""Regression model: `n - 1` in u8 wraps for n = 0 and `n + 1` in u8 wraps for
n = 255. Both helpers reject n = 0 first and compare in the 64-bit height type,
so neither expression is evaluated.""",
    )
)

theorem(
    Theorem(
        name="arena_checked_capacity_add",
        claim="""For ALL 64-bit used, len, limit, checkedCapacityAdd(used, len, limit):
  (1) is some  iff  used + len <= limit over the integers (65-bit sum): a sum that
      does not fit 64 bits is refused, never wrapped,
  (2) when some, equals the exact integer sum, is at least `used` and at least
      `len`, and is at most `limit`.""",
        logic="QF_BV",
        decls=f"""(declare-const used (_ BitVec 64))
(declare-const len (_ BitVec 64))
(declare-const limit (_ BitVec 64))
; @addWithOverflow(used, len): wrapped sum and carry
(define-fun sum () (_ BitVec 64) (bvadd used len))
(define-fun carry () Bool (bvult sum used))
; verified_ops.zig checkedCapacityAdd
(define-fun addSome () Bool (and (not carry) (not (bvugt sum limit))))
(define-fun exactSum () (_ BitVec 65) (bvadd ((_ zero_extend 1) used) ((_ zero_extend 1) len)))""",
        hyps=[],
        goal="""(and
  (= carry (= ((_ extract 64 64) exactSum) #b1))
  (= addSome (bvule exactSum ((_ zero_extend 1) limit)))
  (=> addSome (and (= ((_ zero_extend 1) sum) exactSum)
                   (bvuge sum used)
                   (bvuge sum len)
                   (bvule sum limit))))""",
        sources=src(VERIFIED_OPS, "checkedCapacityAdd"),
    )
)

theorem(
    Theorem(
        name="eip7685_request_types_strictly_ascending",
        claim="""For ALL request type bytes a, b, c, requestTypeFollows (the order test of
EIP-7685 computeRequestsHash) is a strict order:
  (1) irreflexive: a type never follows itself, so a duplicate is refused,
  (2) asymmetric: b following a excludes a following b, so an inversion is refused,
  (3) transitive: accepted neighbours a < b < c give a < c, so in any accepted
      list EVERY pair of request types is distinct and ascending, not only
      adjacent ones,
  (4) total on distinct types: of two different types exactly one order is
      accepted, so every set of types has an accepted arrangement.""",
        logic="QF_BV",
        decls="""(declare-const a (_ BitVec 8))
(declare-const b (_ BitVec 8))
(declare-const c (_ BitVec 8))
; verified_ops.zig requestTypeFollows: previous < current
(define-fun follows ((previous (_ BitVec 8)) (current (_ BitVec 8))) Bool (bvult previous current))""",
        hyps=[],
        goal="""(and
  (not (follows a a))
  (=> (follows a b) (not (follows b a)))
  (=> (and (follows a b) (follows b c)) (and (follows a c) (not (= a c))))
  (=> (not (= a b)) (xor (follows a b) (follows b a))))""",
        sources=src(VERIFIED_OPS, "requestTypeFollows"),
        notes="""Regression model: the earlier test refused only `current < previous`, which
accepts current == previous, i.e. two requests of one type.""",
    )
)

# ---------------------------------------------------------------------------
# ADDMOD compare-subtract path and EXP limb-by-limb square-and-multiply
# ---------------------------------------------------------------------------

WIDE_ARITH = "src/core/wide_arith.zig"

# verified_ops.zig addmodReduced over 256-bit vectors: wrapping add and subtract with
# their carry and borrow flags, exactly as @addWithOverflow / @subWithOverflow give them.
ADDMOD_REDUCED_BV = f"""(declare-const a Word)
(declare-const b Word)
(declare-const m Word)
; sum = @addWithOverflow(a, b): sum[0] wraps, sum[1] is the carry out of bit 255
(define-fun sumLow () Word (bvadd a b))
(define-fun carry () Bool (bvult (bvadd a b) a))
; difference = @subWithOverflow(sum[0], modulus): difference[1] is the borrow
(define-fun difference () Word (bvsub sumLow m))
(define-fun borrow () Bool (bvult sumLow m))
; if (sum[1] != 0 or difference[1] == 0) difference[0] else sum[0]
(define-fun addmodReduced () Word (ite (or carry (not borrow)) difference sumLow))
; verified_ops.zig addmodOperandsReduced: a < modulus and b < modulus
(define-fun operandsReduced () Bool (and (bvult a m) (bvult b m)))
; The exact sum a + b and the operands in 258 bits, where nothing wraps.
(define-fun exactSum () (_ BitVec 258) (bvadd ((_ zero_extend 2) a) ((_ zero_extend 2) b)))
(define-fun wide ((x Word)) (_ BitVec 258) ((_ zero_extend 2) x))"""

theorem(
    Theorem(
        name="addmod_reduced_equiv",
        claim="""For ALL u256 a, b, modulus with a < modulus and b < modulus (the operands
addmodOperandsReduced admits): r = addmodReduced(a, b, modulus) satisfies, over the
exact 258-bit sum a + b (which never wraps),
  (1) r < modulus, and
  (2) a + b = r  or  a + b = r + modulus,
i.e. a + b = q * modulus + r with q in {0, 1} and 0 <= r < modulus. That is the
definition of r = (a + b) mod modulus, so r is exactly the ADDMOD result
(addmodRef). The Zig @addWithOverflow carry is the true bit 256 of the sum (3).""",
        logic="QF_BV",
        decls=ADDMOD_REDUCED_BV,
        hyps=[("both addends are reduced: addmodOperandsReduced(a, b, modulus)", "operandsReduced")],
        goal=f"""(and
  (bvult addmodReduced m)
  (or (= exactSum (wide addmodReduced))
      (= exactSum (bvadd (wide addmodReduced) (wide m))))
  (= carry (= ((_ extract 256 256) exactSum) #b1)))""",
        sources=src(VERIFIED_OPS, "addmodReduced", "addmodOperandsReduced"),
        notes="""Division-free statement of the remainder: the quotient of a sum below
2 * modulus is 0 or 1, so the Euclidean identity is linear. `addmod_reduced_euclid`
proves the same function equal to the Euclidean remainder over the integers.""",
        timeout=120,
    )
)

theorem(
    Theorem(
        name="addmod_reduced_carry_case",
        claim="""For ALL reduced a, b (a < modulus, b < modulus) whose sum a + b >= 2^256:
  (1) addmodReduced returns the wrapped difference, and it equals the exact
      a + b - modulus (computed in 258 bits),
  (2) that value is below modulus and below 2^256, so nothing was lost to the wrap,
  (3) modulus > 2^255: only a modulus with its top bit set reaches this case.
The vacuity file shows the case exists (e.g. modulus = 2^256 - 1, a = b = modulus - 1).""",
        logic="QF_BV",
        decls=ADDMOD_REDUCED_BV,
        hyps=[
            ("both addends are reduced", "operandsReduced"),
            ("the sum needs bit 256: a + b >= 2^256", f"(bvuge exactSum {bv(1 << 256, 258)})"),
        ],
        goal=f"""(and
  carry
  (= addmodReduced difference)
  (= (wide addmodReduced) (bvsub exactSum (wide m)))
  (bvult addmodReduced m)
  (bvugt m {w(1 << 255)}))""",
        sources=src(VERIFIED_OPS, "addmodReduced", "addmodOperandsReduced"),
        timeout=120,
    )
)

theorem(
    Theorem(
        name="addmod_reduced_guard_edges",
        claim="""For ALL u256 a, b, at the three edge moduli:
  (1) modulus = 0: addmodOperandsReduced is false for every a, b, so a zero modulus
      never takes the compare-subtract path (the general path returns 0),
  (2) modulus = 1: addmodOperandsReduced holds exactly for a = b = 0, and then
      addmodReduced = 0,
  (3) modulus = 2^256 - 1: addmodOperandsReduced holds exactly when neither addend
      is 2^256 - 1, and then addmodReduced is a + b when that is below the modulus
      and a + b + 1 (mod 2^256) otherwise, both below the modulus.""",
        logic="QF_BV",
        decls=f"""(declare-const a Word)
(declare-const b Word)
; verified_ops.zig addmodOperandsReduced
(define-fun operandsReduced ((m Word)) Bool (and (bvult a m) (bvult b m)))
; verified_ops.zig addmodReduced
(define-fun addmodReduced ((m Word)) Word
  (let ((sumLow (bvadd a b)))
  (let ((carry (bvult sumLow a)) (borrow (bvult sumLow m)))
    (ite (or carry (not borrow)) (bvsub sumLow m) sumLow))))
(define-fun exactSum () (_ BitVec 258) (bvadd ((_ zero_extend 2) a) ((_ zero_extend 2) b)))""",
        hyps=[],
        goal=f"""(and
  (not (operandsReduced {w(0)}))
  (= (operandsReduced {w(1)}) (and (= a {w(0)}) (= b {w(0)})))
  (=> (operandsReduced {w(1)}) (= (addmodReduced {w(1)}) {w(0)}))
  (= (operandsReduced {ONES256}) (and (not (= a {ONES256})) (not (= b {ONES256}))))
  (=> (operandsReduced {ONES256})
      (and (bvult (addmodReduced {ONES256}) {ONES256})
           (= (addmodReduced {ONES256})
              (ite (bvult exactSum {bv((1 << 256) - 1, 258)}) (bvadd a b) (bvadd (bvadd a b) {w(1)}))))))""",
        sources=src(VERIFIED_OPS, "addmodReduced", "addmodOperandsReduced"),
    )
)

# Integer model of addmodReduced: the two wrapping operations written out with their flags.
ADDMOD_REDUCED_INT = f"""(declare-const a Int)
(declare-const b Int)
(declare-const m Int)
; sum = @addWithOverflow(a, b)
(define-fun carry () Bool (>= (+ a b) {POW256}))
(define-fun sumLow () Int (ite carry (- (+ a b) {POW256}) (+ a b)))
; difference = @subWithOverflow(sum[0], modulus)
(define-fun borrow () Bool (< sumLow m))
(define-fun difference () Int (ite borrow (+ (- sumLow m) {POW256}) (- sumLow m)))
; verified_ops.zig addmodReduced
(define-fun addmodReduced () Int (ite (or carry (not borrow)) difference sumLow))
; verified_ops.zig addmodOperandsReduced
(define-fun operandsReduced () Bool (and (< a m) (< b m)))"""

theorem(
    Theorem(
        name="addmod_reduced_euclid",
        claim="""For ALL u256 a, b, modulus with a < modulus and b < modulus:
  addmodReduced(a, b, modulus) == (a + b) mod modulus,
where a + b is the exact integer sum (up to 2^257 - 2) and mod is the Euclidean
remainder: the unique r with a + b = q * modulus + r, 0 <= r < modulus, q >= 0.
The result is a u256 (0 <= result < 2^256). This is addmodRef on those operands.""",
        logic="QF_NIA",
        solver="z3",
        decls=ADDMOD_REDUCED_INT
        + """
; addmodRef: (a + b) % modulus over the unreduced sum
(declare-const q_ref Int)
(declare-const r_ref Int)""",
        hyps=[
            ("a, b, modulus are u256", f"(and (<= 0 a) (< a {POW256}) (<= 0 b) (< b {POW256}) (<= 0 m) (< m {POW256}))"),
            ("both addends are reduced: addmodOperandsReduced(a, b, modulus)", "operandsReduced"),
            ("r_ref = (a + b) % m", euclid("(+ a b)", "m", "q_ref", "r_ref")),
        ],
        goal=f"""(and (= addmodReduced r_ref)
     (<= 0 addmodReduced)
     (< addmodReduced {POW256})
     (< 0 m))""",
        sources=src(VERIFIED_OPS, "addmodReduced", "addmodOperandsReduced", "addmodRef"),
        notes="""Solved by Z3 over the integers. `addmod_reduced_equiv` proves the bit-vector
form of the same function, with the carry and borrow flags of the 256-bit operations.""",
    )
)

theorem(
    Theorem(
        name="addmod_fast_path_dispatch_total",
        claim="""For ALL u256 a, b, modulus, including modulus = 0, modulus = 1,
modulus = 2^256 - 1 and sums a + b >= 2^256: wide_arith.addmod, which the ADDMOD
handler runs, returns
  0                       if modulus = 0,
  (a + b) mod modulus     otherwise (exact integer sum, Euclidean remainder),
GIVEN that its general path (Knuth algorithm D over the five-limb sum) returns that
same value. The theorem is about the dispatch: the compare-subtract path is taken
only where it is exact, and never for modulus = 0.""",
        logic="QF_NIA",
        solver="z3",
        decls=ADDMOD_REDUCED_INT
        + """
; The ADDMOD specification (addmodRef): 0 for a zero modulus, else the remainder r_ref.
(declare-const q_ref Int)
(declare-const r_ref Int)
(define-fun spec () Int (ite (= m 0) 0 r_ref))
; wide_arith.zig addmod: if (addmodOperandsReduced) return addmodReduced; else the
; general path, whose result is ASSUMED equal to the specification.
(define-fun addmod () Int (ite operandsReduced addmodReduced spec))""",
        hyps=[
            ("a, b, modulus are u256", f"(and (<= 0 a) (< a {POW256}) (<= 0 b) (< b {POW256}) (<= 0 m) (< m {POW256}))"),
            ("r_ref = (a + b) % m when m > 0", f"(=> (> m 0) {euclid('(+ a b)', 'm', 'q_ref', 'r_ref')})"),
        ],
        goal=f"""(and (= addmod spec)
     (=> (= m 0) (= addmod 0))
     (=> (= m 1) (= addmod 0))
     (=> operandsReduced (> m 0))
     (<= 0 addmod)
     (< addmod {POW256}))""",
        sources=src(VERIFIED_OPS, "addmodReduced", "addmodOperandsReduced", "addmodRef") + src(WIDE_ARITH, "addmod"),
        notes="""The general path is not modeled here; `wide_arith.zig` tests it against 512-bit
arithmetic, and the opcode, state and fuzz suites against the reference interpreter.""",
    )
)

EXP_LIMBS = 4
EXP_LIMB_BITS = 64


def exp_ref_model(elem: str, one: str, op: str) -> List[str]:
    """expRef unrolled 256 times. After k iterations `remaining = exponent >> k`; once it
    is zero the loop has exited and the state no longer changes."""
    out = []
    if op:
        out += [f"(define-fun ref_result_0 () {elem} {one})", f"(define-fun ref_power_0 () {elem} base)"]
    for k in range(EXP_LIMBS * EXP_LIMB_BITS):
        out.append(f"(define-fun ref_runs_{k} () Bool (not (= (bvlshr exponent {w(k)}) {w(0)})))")
        out.append(f"(define-fun ref_bit_{k} () Bool (= ((_ extract {k} {k}) exponent) #b1))")
        if op:
            out.append(
                f"(define-fun ref_result_{k + 1} () {elem} "
                f"(ite (and ref_runs_{k} ref_bit_{k}) ({op} ref_result_{k} ref_power_{k}) ref_result_{k}))"
            )
            out.append(
                f"(define-fun ref_power_{k + 1} () {elem} "
                f"(ite ref_runs_{k} ({op} ref_power_{k} ref_power_{k}) ref_power_{k}))"
            )
    return out


def exp_limbs_model(elem: str, one: str, op: str) -> List[str]:
    """expBySquaring unrolled: the limb scan, the 64-step loops over the low limbs, and
    the loop over the top limb with its `break` before the square."""
    limb = lambda v: bv(v, EXP_LIMB_BITS)
    out = []
    for j in range(EXP_LIMBS):
        out.append(f"(define-fun limb_{j} () (_ BitVec 64) ((_ extract {64 * j + 63} {64 * j}) exponent))")
    # while (count > 0 and limbs[count - 1] == 0) count -= 1;
    scan = "#b000"
    for j in range(EXP_LIMBS):
        scan = f"(ite (not (= limb_{j} {limb(0)})) {bv(j + 1, 3)} {scan})"
    out.append(f"(define-fun count () (_ BitVec 3) {scan})")
    if op:
        out.append(f"(define-fun new_result_0 () {elem} {one})")
        out.append(f"(define-fun new_power_0 () {elem} base)")
    step = 0
    for j in range(EXP_LIMBS):
        # limbs[0 .. count - 1] are the low limbs; limbs[count - 1] is the top limb.
        out.append(f"(define-fun low_{j} () Bool (bvult {bv(j + 1, 3)} count))")
        out.append(f"(define-fun top_{j} () Bool (= {bv(j + 1, 3)} count))")
        for i in range(EXP_LIMB_BITS):
            bits = f"(bvlshr limb_{j} {limb(i)})"
            # The top loop reaches iteration i unless an earlier `bits == 0` broke out of it.
            out.append(f"(define-fun new_runs_{step} () Bool (or low_{j} (and top_{j} (not (= {bits} {limb(0)})))))")
            # It squares unless `bits >>= 1` left nothing: `if (bits == 0) break;`.
            out.append(
                f"(define-fun new_squares_{step} () Bool (or low_{j} (and top_{j} "
                f"(not (= (bvlshr limb_{j} {limb(i + 1)}) {limb(0)})))))"
                if i + 1 < EXP_LIMB_BITS
                else f"(define-fun new_squares_{step} () Bool low_{j})"
            )
            out.append(f"(define-fun new_bit_{step} () Bool (= ((_ extract {i} {i}) limb_{j}) #b1))")
            if op:
                out.append(
                    f"(define-fun new_result_{step + 1} () {elem} "
                    f"(ite (and new_runs_{step} new_bit_{step}) ({op} new_result_{step} new_power_{step}) new_result_{step}))"
                )
                out.append(
                    f"(define-fun new_power_{step + 1} () {elem} "
                    f"(ite new_squares_{step} ({op} new_power_{step} new_power_{step}) new_power_{step}))"
                )
            step += 1
    return out


def count_true(prefix: str, n: int) -> str:
    """Number of true `prefix_k` for k in [0, n), as a 16-bit vector."""
    return "(bvadd " + " ".join(f"(ite {prefix}_{k} #x0001 #x0000)" for k in range(n)) + ")"


theorem(
    Theorem(
        name="exp_limbs_equiv",
        claim="""For ALL 2^256 exponents, ALL bases, and EVERY binary operation `mul` on EVERY
set of values with EVERY element `one`: expBySquaring(base, exponent), unrolled in
full (the limb scan, 64 steps per low limb, the top limb's loop with its break), is
the same value as expRef(base, exponent), the 256-step square-and-multiply loop
over a 256-bit shift. In particular exponent = 0 gives `one`.
Instantiating mul := wrapping u256 multiplication and one := 1 gives the Zig
functions, so EXP's limb-by-limb loop with the trailing square omitted returns
exactly base ^ exponent mod 2^256 as the classic loop computes it.""",
        logic="QF_UFBV",
        solver="z3",
        decls="\n".join(
            [
                "; Values are an uninterpreted sort and multiplication an uninterpreted function:",
                "; the proof uses no property of multiplication, so it holds for u256 `*%`.",
                "(declare-sort Elem 0)",
                "(declare-const one Elem)",
                "(declare-fun mul (Elem Elem) Elem)",
                "(declare-const base Elem)",
                "(declare-const exponent Word)",
                "; verified_ops.zig expRef",
            ]
            + exp_ref_model("Elem", "one", "mul")
            + ["; verified_ops.zig expBySquaring"]
            + exp_limbs_model("Elem", "one", "mul")
            + [
                "; if (count == 0) return 1;",
                "(define-fun expBySquaring () Elem (ite (= count #b000) one new_result_256))",
                "(define-fun expRef () Elem ref_result_256)",
            ]
        ),
        hyps=[],
        goal=f"""(and (= expBySquaring expRef)
     (=> (= exponent {w(0)}) (= expBySquaring one)))""",
        sources=src(VERIFIED_OPS, "expBySquaring", "expRef"),
        notes="""Solved by Z3 (Bitwuzla does not decide equalities over uninterpreted sorts). The
two loops multiply the same operands in the same order; they differ only in how
they walk the exponent and in the last square, whose result expRef never reads.""",
        timeout=300,
    )
)

theorem(
    Theorem(
        name="exp_limbs_terminates_and_skips_last_square",
        claim="""For ALL 2^256 exponents, counting loop iterations of the unrolled models:
  (1) expBySquaring executes exactly as many multiply-or-skip steps as expRef, one
      per exponent bit up to the highest set bit, so at most 256,
  (2) for exponent > 0 it squares exactly one time fewer than expRef (which squares
      once per step); for exponent = 0 both do nothing,
  (3) termination: the top limb's loop takes its `break` (no step runs after the
      bits run out), so the 64-iteration bound of that loop is never what ends it
      short of the answer, and no step runs in a limb above the top limb,
  (4) the limb scan picks count = 0 exactly for exponent = 0.""",
        logic="QF_BV",
        decls="\n".join(
            ["(declare-const exponent Word)", "; verified_ops.zig expRef (iteration predicates only)"]
            + exp_ref_model("", "", "")
            + ["; verified_ops.zig expBySquaring (iteration predicates only)"]
            + exp_limbs_model("", "", "")
            + [
                f"(define-fun ref_steps () (_ BitVec 16) {count_true('ref_runs', 256)})",
                f"(define-fun new_steps () (_ BitVec 16) {count_true('new_runs', 256)})",
                f"(define-fun new_squares () (_ BitVec 16) {count_true('new_squares', 256)})",
            ]
        ),
        hyps=[],
        goal=f"""(and
  (= new_steps ref_steps)
  (bvule new_steps #x0100)
  (ite (= exponent {w(0)})
       (and (= new_steps #x0000) (= new_squares #x0000))
       (= (bvadd new_squares #x0001) ref_steps))
  (=> (not (= exponent {w(0)})) (not new_squares_255))
  (= (= count #b000) (= exponent {w(0)}))
  {" ".join(f"(= new_runs_{k} ref_runs_{k})" for k in range(256))})""",
        sources=src(VERIFIED_OPS, "expBySquaring", "expRef"),
        notes="""The last conjuncts state step-by-step agreement: iteration k of the limb walk
runs exactly when iteration k of the 256-bit shift loop does (exponent >> k != 0).""",
        timeout=120,
    )
)


# ---------------------------------------------------------------------------
# Native JIT (src/jit): EXP gas, block stack bounds, page rounding, cache index
# ---------------------------------------------------------------------------

JIT_HELPERS = "src/jit/runtime_helpers.zig"
JIT_ANALYSIS = "src/jit/analysis.zig"
JIT_CODEGEN = "src/jit/codegen.zig"
JIT_MEM = "src/jit/jit_mem.zig"
JIT_CACHE = "src/jit/jit_cache.zig"

theorem(
    Theorem(
        name="jit_exp_gas_matches_interpreter",
        claim="""For ALL 2^256 exponents and ALL u32 byte gas, the JIT's EXP helper charges what
the interpreter charges:
  (1) exponentBytes(exp) = expGasByteLenRef(exp), the interpreter's reference byte length,
  (2) the u32 subtraction 256 - @clz(exp) never underflows and the result is at most 32,
  (3) the u128 product byte_gas * exponentBytes(exp) stays below 2^37, so it is the
      mathematical product: no wrap in ReleaseFast, no trap in Debug/ReleaseSafe,
  (4) with the two historical schedules the dynamic charge is at most 320 gas
      (10 per byte, before Spurious Dragon) and 1600 gas (50 per byte, EIP-160).""",
        logic="QF_BV",
        decls=f"""(declare-const exp Word)
(declare-const byte_gas (_ BitVec 32))
{clz_binary_search_fun("zigClz")}
; runtime_helpers.zig exponentBytes: (256 - @as(u32, @clz(exponent)) + 7) / 8
(define-fun exponentBytes ((e Word)) (_ BitVec 32)
  (bvudiv (bvadd (bvsub #x00000100 ((_ extract 31 0) (zigClz e))) #x00000007) #x00000008))
; verified_ops.zig expGasByteLenRef, loop unrolled 32 times
(define-fun expGasByteLenRef ((e Word)) (_ BitVec 32)
  {exp_ref_unrolled("e")})
; runtime_helpers.zig exp: @as(u128, byte_gas) * exponentBytes(exponent)
(define-fun cost () (_ BitVec 128)
  (bvmul ((_ zero_extend 96) byte_gas) ((_ zero_extend 96) (exponentBytes exp))))""",
        hyps=[],
        goal=f"""(and (bvule (zigClz exp) {w(256)})
     (= (exponentBytes exp) (expGasByteLenRef exp))
     (bvule (exponentBytes exp) #x00000020)
     (bvult cost {bv(1 << 37, 128)})
     (=> (= byte_gas #x0000000a) (bvule cost {bv(320, 128)}))
     (=> (= byte_gas #x00000032) (bvule cost {bv(1600, 128)})))""",
        sources=src(JIT_HELPERS, "exponentBytes", "exp") + src(VERIFIED_OPS, "expGasByteLenRef"),
        notes="""The byte gas is a compile option (src/jit/options.zig exp_byte_gas) that the native
code passes to the helper; this theorem covers every value it can take.""",
    )
)

JIT_STACK_CAPACITY = 1024
JIT_MAX_CODE = 24576
JIT_MAX_POPS = 17  # SWAP16
JIT_MAX_EFFECT = JIT_MAX_CODE * JIT_MAX_POPS

theorem(
    Theorem(
        name="jit_block_stack_bounds_cap_equiv",
        claim="""A block's stack needs are stored in u16 after capping at stack_capacity + 1. For ALL
running minima `lowest` and maxima `highest` a block of at most 24576 instructions can
produce, and ALL stack heights depth <= 1024:
  (1) both capped values are non-negative and fit u16, so `@intCast` is lossless,
  (2) the native underflow check `(base - sp) < min_stack * 32` fires exactly when the
      block pops below the stack: depth < -lowest,
  (3) the native overflow check `(sp - limit) < max_growth * 32` fires exactly when the
      block grows past the stack: depth + highest > 1024,
so capping changes no outcome, and the u64 products by 32 cannot wrap.""",
        logic="QF_BV",
        decls=f"""(declare-const lowest (_ BitVec 32))
(declare-const highest (_ BitVec 32))
(declare-const depth (_ BitVec 64))
(define-fun cap () (_ BitVec 32) {bv(JIT_STACK_CAPACITY + 1, 32)})
; analysis.zig Open.close: @min(-self.lowest, cap) and @min(self.highest, cap)
(define-fun minStack () (_ BitVec 32) (let ((need (bvneg lowest))) (ite (bvslt need cap) need cap)))
(define-fun maxGrowth () (_ BitVec 32) (ite (bvslt highest cap) highest cap))
; codegen.zig emitBlock: sub x9, base, sp ; cmp x9, #(min_stack * 32) ; b.lo underflow
(define-fun nativeUnderflow () Bool
  (bvult (bvmul depth {bv(32, 64)}) (bvmul ((_ zero_extend 32) minStack) {bv(32, 64)})))
; codegen.zig emitBlock: sub x9, sp, limit ; cmp x9, #(max_growth * 32) ; b.lo overflow
(define-fun free () (_ BitVec 64) (bvsub {bv(JIT_STACK_CAPACITY, 64)} depth))
(define-fun nativeOverflow () Bool
  (bvult (bvmul free {bv(32, 64)}) (bvmul ((_ zero_extend 32) maxGrowth) {bv(32, 64)})))""",
        hyps=[
            ("Open.add keeps lowest <= 0 (it starts at 0 and only takes minima)", f"(bvsle lowest {bv(0, 32)})"),
            (
                "at most 24576 instructions, each popping at most 17 items",
                f"(bvsge lowest (bvneg {bv(JIT_MAX_EFFECT, 32)}))",
            ),
            ("Open.add keeps highest >= 0 (it starts at 0 and only takes maxima)", f"(bvsge highest {bv(0, 32)})"),
            ("at most 24576 instructions, each pushing at most 17 items", f"(bvsle highest {bv(JIT_MAX_EFFECT, 32)})"),
            ("RunGuard.validate: the stack holds at most 1024 items", f"(bvule depth {bv(JIT_STACK_CAPACITY, 64)})"),
        ],
        goal=f"""(and (bvsge minStack {bv(0, 32)}) (bvule minStack #x0000ffff)
     (bvsge maxGrowth {bv(0, 32)}) (bvule maxGrowth #x0000ffff)
     (= nativeUnderflow (bvult depth ((_ zero_extend 32) (bvneg lowest))))
     (= nativeOverflow (bvult free ((_ zero_extend 32) highest))))""",
        sources=src(JIT_ANALYSIS, "close", "add") + src(JIT_CODEGEN, "emitBlock"),
    )
)

theorem(
    Theorem(
        name="jit_mapped_len_page_rounding",
        claim="""For ALL usize code lengths and every power-of-two page size from 4 KiB to 64 KiB,
mappedLen(code_len, page):
  (1) reports OutOfMemory exactly when code_len + page - 1 exceeds maxInt(usize), so the
      rounding can neither wrap (ReleaseFast) nor trap (Debug/ReleaseSafe),
  (2) otherwise returns a multiple of the page size,
  (3) that is at least code_len, and less than one page above it.""",
        logic="QF_BV",
        decls=f"""(declare-const len (_ BitVec 64))
(declare-const page (_ BitVec 64))
; jit_mem.zig mappedLen: std.math.add(usize, code_len, page - 1) catch return error.OutOfMemory
(define-fun sum65 () (_ BitVec 65)
  (bvadd ((_ zero_extend 1) len) ((_ zero_extend 1) (bvsub page {bv(1, 64)}))))
(define-fun refused () Bool (= ((_ extract 64 64) sum65) #b1))
(define-fun padded () (_ BitVec 64) ((_ extract 63 0) sum65))
; jit_mem.zig mappedLen: padded - padded % page
(define-fun mapped () (_ BitVec 64) (bvsub padded (bvurem padded page)))""",
        hyps=[
            ("the page size is a power of two", f"(= (bvand page (bvsub page {bv(1, 64)})) {bv(0, 64)})"),
            ("from 4 KiB (x86_64, AArch64 Linux)", f"(bvuge page {bv(4096, 64)})"),
            ("to 64 KiB (AArch64 with large pages; macOS uses 16 KiB)", f"(bvule page {bv(65536, 64)})"),
        ],
        goal=f"""(and (= refused (bvugt len (bvsub {bv(2**64 - 1, 64)} (bvsub page {bv(1, 64)}))))
     (=> (not refused)
         (and (= (bvurem mapped page) {bv(0, 64)})
              (bvuge mapped len)
              (bvult (bvsub mapped len) page))))""",
        sources=src(JIT_MEM, "mappedLen"),
    )
)

theorem(
    Theorem(
        name="jit_cache_home_slot_in_range",
        claim="""For ALL 64-bit tags and every slot count 2^k the cache can allocate (k from 2 to 31:
at least 4 slots, at most 2 * max_capacity), the first probe slot
(tag *% 0xD6E8FEB86659FD93) >> (64 - k) is below the slot count, and the shift 64 - k
fits the u6 the cache stores. Every index into `slots` and `tags` starts in range.""",
        logic="QF_BV",
        decls=f"""(declare-const tag (_ BitVec 64))
(declare-const k (_ BitVec 64))
(define-fun slotCount () (_ BitVec 64) (bvshl {bv(1, 64)} k))
; jit_cache.zig init: home_shift = 64 - log2(slot_count)
(define-fun homeShift () (_ BitVec 64) (bvsub {bv(64, 64)} k))
; jit_cache.zig home: (tag *% 0xD6E8_FEB8_6659_FD93) >> self.home_shift
(define-fun home () (_ BitVec 64) (bvlshr (bvmul tag #xd6e8feb86659fd93) homeShift))""",
        hyps=[
            ("init allocates at least 4 slots", f"(bvuge k {bv(2, 64)})"),
            ("init refuses capacities above 2^30, so at most 2^31 slots", f"(bvule k {bv(31, 64)})"),
        ],
        goal=f"""(and (bvult home slotCount)
     (bvule homeShift {bv(63, 64)}))""",
        sources=src(JIT_CACHE, "home", "init"),
    )
)


# ---------------------------------------------------------------------------
# Solver driver
# ---------------------------------------------------------------------------


@dataclasses.dataclass
class Job:
    theorem: str
    kind: str  # "proof" or "vacuity"
    path: Path
    expected: str
    timeout: int = 0
    solver: str = ""


@dataclasses.dataclass
class Outcome:
    job: Job
    solver: str
    answer: str
    seconds: float
    detail: str = ""


def solver_cmd(solver: str, path: Path, timeout: int) -> List[str]:
    if solver == "bitwuzla":
        return ["bitwuzla", f"--time-limit={timeout * 1000}", str(path)]
    return ["z3", f"-T:{timeout}", str(path)]


def run_solver(solver: str, job: Job, timeout: int) -> Outcome:
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            solver_cmd(solver, job.path, timeout), capture_output=True, text=True, timeout=timeout + 5
        )
    except subprocess.TimeoutExpired:
        return Outcome(job, solver, "timeout", time.monotonic() - t0)
    dt = time.monotonic() - t0
    lines = [l.strip() for l in proc.stdout.splitlines() if l.strip()]
    answer = lines[0] if lines else "error"
    if answer not in ("sat", "unsat", "unknown"):
        return Outcome(job, solver, "error", dt, (proc.stdout + proc.stderr).strip()[:2000])
    detail = ""
    if answer != job.expected and answer == "sat":
        detail = counterexample(solver, job.path, timeout)
    return Outcome(job, solver, answer, dt, detail)


def counterexample(solver: str, path: Path, timeout: int) -> str:
    text = path.read_text().replace("(check-sat)\n(exit)", "(check-sat)\n(get-model)\n(exit)")
    text = text.replace("(set-logic", "(set-option :produce-models true)\n(set-logic", 1)
    cex = path.with_suffix(".cex.smt2")
    cex.write_text(text)
    try:
        proc = subprocess.run(solver_cmd(solver, cex, timeout), capture_output=True, text=True, timeout=timeout + 5)
        return proc.stdout.strip()[:4000]
    except subprocess.TimeoutExpired:
        return "(counterexample extraction timed out)"
    finally:
        cex.unlink()


# ---------------------------------------------------------------------------
# Opcode table audit
# ---------------------------------------------------------------------------

# Cancun + Osaka (EIP-7939 CLZ) opcode specification.
# (name, inputs delta, outputs alpha, constant gas charged before dynamic gas)
# Constant gas follows ethereum/execution-specs (osaka) `charge_gas` constants; warm-access
# opcodes (EIP-2929) list the warm cost, with the cold surcharge dynamic.
SPEC: Dict[int, Tuple[str, int, int, int]] = {
    0x00: ("STOP", 0, 0, 0),
    0x01: ("ADD", 2, 1, 3), 0x02: ("MUL", 2, 1, 5), 0x03: ("SUB", 2, 1, 3), 0x04: ("DIV", 2, 1, 5),
    0x05: ("SDIV", 2, 1, 5), 0x06: ("MOD", 2, 1, 5), 0x07: ("SMOD", 2, 1, 5), 0x08: ("ADDMOD", 3, 1, 8),
    0x09: ("MULMOD", 3, 1, 8), 0x0A: ("EXP", 2, 1, 10), 0x0B: ("SIGNEXTEND", 2, 1, 5),
    0x10: ("LT", 2, 1, 3), 0x11: ("GT", 2, 1, 3), 0x12: ("SLT", 2, 1, 3), 0x13: ("SGT", 2, 1, 3),
    0x14: ("EQ", 2, 1, 3), 0x15: ("ISZERO", 1, 1, 3), 0x16: ("AND", 2, 1, 3), 0x17: ("OR", 2, 1, 3),
    0x18: ("XOR", 2, 1, 3), 0x19: ("NOT", 1, 1, 3), 0x1A: ("BYTE", 2, 1, 3), 0x1B: ("SHL", 2, 1, 3),
    0x1C: ("SHR", 2, 1, 3), 0x1D: ("SAR", 2, 1, 3), 0x1E: ("CLZ", 1, 1, 5),
    0x20: ("KECCAK256", 2, 1, 30),
    0x30: ("ADDRESS", 0, 1, 2), 0x31: ("BALANCE", 1, 1, 100), 0x32: ("ORIGIN", 0, 1, 2),
    0x33: ("CALLER", 0, 1, 2), 0x34: ("CALLVALUE", 0, 1, 2), 0x35: ("CALLDATALOAD", 1, 1, 3),
    0x36: ("CALLDATASIZE", 0, 1, 2), 0x37: ("CALLDATACOPY", 3, 0, 3), 0x38: ("CODESIZE", 0, 1, 2),
    0x39: ("CODECOPY", 3, 0, 3), 0x3A: ("GASPRICE", 0, 1, 2), 0x3B: ("EXTCODESIZE", 1, 1, 100),
    0x3C: ("EXTCODECOPY", 4, 0, 100), 0x3D: ("RETURNDATASIZE", 0, 1, 2), 0x3E: ("RETURNDATACOPY", 3, 0, 3),
    0x3F: ("EXTCODEHASH", 1, 1, 100),
    0x40: ("BLOCKHASH", 1, 1, 20), 0x41: ("COINBASE", 0, 1, 2), 0x42: ("TIMESTAMP", 0, 1, 2),
    0x43: ("NUMBER", 0, 1, 2), 0x44: ("PREVRANDAO", 0, 1, 2), 0x45: ("GASLIMIT", 0, 1, 2),
    0x46: ("CHAINID", 0, 1, 2), 0x47: ("SELFBALANCE", 0, 1, 5), 0x48: ("BASEFEE", 0, 1, 2),
    0x49: ("BLOBHASH", 1, 1, 3), 0x4A: ("BLOBBASEFEE", 0, 1, 2),
    0x50: ("POP", 1, 0, 2), 0x51: ("MLOAD", 1, 1, 3), 0x52: ("MSTORE", 2, 0, 3), 0x53: ("MSTORE8", 2, 0, 3),
    0x54: ("SLOAD", 1, 1, 100), 0x55: ("SSTORE", 2, 0, 0), 0x56: ("JUMP", 1, 0, 8), 0x57: ("JUMPI", 2, 0, 10),
    0x58: ("PC", 0, 1, 2), 0x59: ("MSIZE", 0, 1, 2), 0x5A: ("GAS", 0, 1, 2), 0x5B: ("JUMPDEST", 0, 0, 1),
    0x5C: ("TLOAD", 1, 1, 100), 0x5D: ("TSTORE", 2, 0, 100), 0x5E: ("MCOPY", 3, 0, 3), 0x5F: ("PUSH0", 0, 1, 2),
    0xF0: ("CREATE", 3, 1, 32000), 0xF1: ("CALL", 7, 1, 100), 0xF2: ("CALLCODE", 7, 1, 100),
    0xF3: ("RETURN", 2, 0, 0), 0xF4: ("DELEGATECALL", 6, 1, 100), 0xF5: ("CREATE2", 4, 1, 32000),
    0xFA: ("STATICCALL", 6, 1, 100), 0xFD: ("REVERT", 2, 0, 0), 0xFE: ("INVALID", 0, 0, 0),
    0xFF: ("SELFDESTRUCT", 1, 0, 5000),
}
for _i in range(32):
    SPEC[0x60 + _i] = (f"PUSH{_i + 1}", 0, 1, 3)
for _i in range(16):
    SPEC[0x80 + _i] = (f"DUP{_i + 1}", _i + 1, _i + 2, 3)
    SPEC[0x90 + _i] = (f"SWAP{_i + 1}", _i + 2, _i + 2, 3)
for _i in range(5):
    SPEC[0xA0 + _i] = (f"LOG{_i}", _i + 2, 0, 375 + 375 * _i)

# Documented Guillotine conventions where the table's static gas intentionally differs from
# the execution-specs constant. Each is reported as NOTE, never silently accepted.
GAS_CONVENTIONS: Dict[int, Tuple[int, str]] = {
    0xF0: (0, "CreateGas 32000 is charged with EIP-3860 initcode word gas in Evm.executeCreate"),
    0xF5: (0, "CreateGas 32000 is charged with EIP-1014/3860 word gas in Evm.executeCreate2"),
}

# Opcodes the frame maps to the `invalid` handler although the table carries metadata.
WITHDRAWN = {0xF6: "AUTH (EIP-3074, withdrawn)", 0xF7: "AUTHCALL (EIP-3074, withdrawn)"}


class Expr:
    """Tiny integer expression evaluator for the opcode table (ints, names, + - * only)."""

    def __init__(self, names: Dict[str, int]):
        self.names = names

    def eval(self, text: str) -> int:
        text = re.sub(r"@as\(\s*u\d+\s*,\s*", "(", text)
        text = re.sub(r"@(?:intFromEnum|backingInt)\(\s*Opcode\.(\w+)\s*\)", r"OPCODE_\1", text)
        text = text.replace("GasConstants.", "GC_")
        tree = ast.parse(text.strip(), mode="eval")
        return self._ev(tree.body)

    def _ev(self, node: ast.AST) -> int:
        if isinstance(node, ast.Constant) and isinstance(node.value, int):
            return node.value
        if isinstance(node, ast.Name):
            if node.id not in self.names:
                raise KeyError(f"unknown name `{node.id}`")
            return self.names[node.id]
        if isinstance(node, ast.BinOp) and type(node.op) in (ast.Add, ast.Sub, ast.Mult):
            l, r = self._ev(node.left), self._ev(node.right)
            return l + r if isinstance(node.op, ast.Add) else l - r if isinstance(node.op, ast.Sub) else l * r
        raise ValueError(f"unsupported expression node {ast.dump(node)}")


def join_table_statements(lines: List[str]) -> List[str]:
    """Fold an `info[...] = .{ ... };` initializer that `zig fmt` spread over several
    lines into its first line. The lines it occupied become empty, so every other
    line keeps its number."""
    out: List[str] = []
    n = 0
    while n < len(lines):
        raw = lines[n]
        if "info[" in raw and re.search(r"=\s*\.\{\s*$", raw):
            parts = [raw.rstrip()]
            end = n + 1
            while end < len(lines) and not lines[end].strip().startswith("};"):
                parts.append(lines[end].strip())
                end += 1
            if end < len(lines):
                joined = " ".join(parts) + " };"
                # A trailing comma before the closing brace is not part of the last field.
                out.append(re.sub(r",\s*\};", " };", joined))
                out.extend([""] * (end - n))
                n = end + 1
                continue
        out.append(raw)
        n += 1
    return out


def parse_opcode_table() -> Tuple[Dict[int, Tuple[int, int, int, int]], List[str]]:
    """Return {opcode: (gas, inputs, outputs, line)} from opcode_data.zig, plus parse errors."""
    names: Dict[str, int] = {}
    for m in re.finditer(r"pub const (\w+)\s*:\s*u\d+\s*=\s*(\d+)\s*;", read_source(GAS_CONSTANTS)):
        names["GC_" + m.group(1)] = int(m.group(2))
    enum_text = read_source(OPCODE_ENUM)
    enum_body = enum_text[enum_text.index("pub const Opcode = enum(u8) {") :]
    enum_body = enum_body[: enum_body.index("\n};")]
    for m in re.finditer(r"^\s*(\w+)\s*=\s*0x([0-9a-fA-F]+)\s*,", enum_body, re.M):
        names["OPCODE_" + m.group(1)] = int(m.group(2), 16)
    ev = Expr(names)

    text = read_source(OPCODE_DATA)
    body = text[text.index("pub const OPCODE_INFO") :]
    body = body[: body.index("break :blk info;")]
    base_line = text[: text.index("pub const OPCODE_INFO")].count("\n") + 1
    table: Dict[int, Tuple[int, int, int, int]] = {}
    errors: List[str] = []
    assign = re.compile(
        r"info\[(?P<idx>[^\]]+)\]\s*=\s*\.\{\s*\.gas_cost\s*=\s*(?P<gas>[^,]+?)\s*,\s*"
        r"\.stack_inputs\s*=\s*(?P<inp>.+?)\s*,\s*\.stack_outputs\s*=\s*(?P<out>[^}]+?)\s*\}\s*;"
    )
    loop_re = re.compile(r"while\s*\(\s*i\s*(<=|<)\s*(\d+)\s*\)")
    loop: Optional[range] = None
    lines = join_table_statements(body.splitlines())
    for n, raw in enumerate(lines):
        lm = loop_re.search(raw)
        if lm:
            hi = int(lm.group(2)) + (1 if lm.group(1) == "<=" else 0)
            loop = range(0, hi)
            continue
        m = assign.search(raw)
        if not m:
            if "info[" in raw and "=" in raw and not raw.strip().startswith("var info"):
                errors.append(f"{OPCODE_DATA}:{base_line + n}: unparsed table line: {raw.strip()}")
            continue
        uses_i = re.search(r"\bi\b", m.group("idx")) is not None
        iters = loop if uses_i and loop is not None else [None]
        for i in iters:
            local = dict(names)
            if i is not None:
                local["i"] = i
            ev.names = local
            try:
                idx = ev.eval(m.group("idx"))
                gas = ev.eval(m.group("gas"))
                inp = ev.eval(m.group("inp"))
                out = ev.eval(m.group("out"))
            except (KeyError, ValueError, SyntaxError) as exc:
                errors.append(f"{OPCODE_DATA}:{base_line + n}: {exc}")
                continue
            if idx in table:
                errors.append(f"{OPCODE_DATA}:{base_line + n}: opcode 0x{idx:02x} assigned twice")
            table[idx] = (gas, inp, out, base_line + n)
        if uses_i and "}" in "".join(lines[n + 1 : n + 2]):
            loop = None
    return table, errors


def audit_opcode_table() -> Tuple[List[str], List[str], List[str]]:
    """Return (errors, warnings, notes)."""
    table, errors = parse_opcode_table()
    warnings: List[str] = []
    notes: List[str] = []
    data = read_source(OPCODE_DATA)
    dup_rule = "return (opcode - 0x80) + 1;" in data
    swap_rule = "return (opcode - 0x90) + 2;" in data
    if not dup_rule or not swap_rule:
        errors.append(f"{OPCODE_DATA}: getMinStackRequired DUP/SWAP depth rules not found")

    for op in range(256):
        entry = table.get(op)
        gas, inp, out, line = entry if entry else (0, 0, 0, 0)
        loc = f"{OPCODE_DATA}:{line}" if line else OPCODE_DATA
        for field, val in (("gas_cost", gas), ("stack_inputs", inp), ("stack_outputs", out)):
            limit = 0xFFFF if field == "gas_cost" else 0xF
            if not 0 <= val <= limit:
                errors.append(f"{loc}: 0x{op:02x} {field} = {val} does not fit its field type")
        if op not in SPEC:
            if op in WITHDRAWN:
                if entry and (gas, inp, out) != (0, 0, 0):
                    warnings.append(
                        f"{loc}: 0x{op:02x} {WITHDRAWN[op]} is undefined in Cancun/Osaka but the table "
                        f"carries gas={gas} in={inp} out={out}. frame_handlers.zig maps it to `invalid`, so "
                        "execution still halts exceptionally with all gas consumed; static block analysis "
                        "may report StackUnderflow/OutOfGas instead of InvalidOpcode. Expected (0, 0, 0)."
                    )
                continue
            if entry and (gas, inp, out) != (0, 0, 0):
                errors.append(f"{loc}: 0x{op:02x} is undefined in Cancun/Osaka but has gas={gas} in={inp} out={out}")
            continue
        name, delta, alpha, spec_gas = SPEC[op]
        if not entry:
            errors.append(f"{OPCODE_DATA}: 0x{op:02x} {name} is defined in the spec but missing from OPCODE_INFO")
            continue
        if 0x80 <= op <= 0x9F:
            # Table stores DUP/SWAP as net effect; required depth comes from getMinStackRequired.
            depth = (op - 0x80 + 1) if op <= 0x8F else (op - 0x90 + 2)
            if out - inp != alpha - delta:
                errors.append(f"{loc}: 0x{op:02x} {name} net stack effect {out - inp} != spec {alpha - delta}")
            if depth != delta:
                errors.append(f"{loc}: 0x{op:02x} {name} required depth {depth} != spec {delta}")
        elif (inp, out) != (delta, alpha):
            errors.append(f"{loc}: 0x{op:02x} {name} stack (in={inp}, out={out}) != spec (in={delta}, out={alpha})")
        expected_gas = spec_gas
        if op in GAS_CONVENTIONS:
            expected_gas, why = GAS_CONVENTIONS[op]
            notes.append(f"{loc}: 0x{op:02x} {name} static gas {gas} (spec constant {spec_gas}): {why}")
        if gas != expected_gas:
            errors.append(f"{loc}: 0x{op:02x} {name} gas_cost {gas} != spec {expected_gas}")
    notes.append(
        f"{OPCODE_DATA}: DUPn/SWAPn are stored as net effect (0,1)/(0,0); depth n / n+1 verified via getMinStackRequired"
    )
    notes.append(f"audited {len(table)} table entries against {len(SPEC)} Cancun/Osaka opcodes")
    return errors, warnings, notes


# ---------------------------------------------------------------------------
# Model pins (drift guard)
# ---------------------------------------------------------------------------


def all_sources() -> List[SourceRef]:
    seen: Dict[Tuple[str, str], SourceRef] = {}
    for t in THEOREMS:
        for ref in t.sources:
            seen[(ref.path, ref.fn)] = ref
    return sorted(seen.values(), key=lambda r: (r.path, r.fn))


def check_pins(update: bool) -> List[str]:
    current = {f"{r.path}::{r.fn}": fn_hash(r) for r in all_sources()}
    if update:
        PINS_FILE.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n")
        return []
    # Fail closed: a missing pin file must never be regenerated silently, or
    # unreviewed source drift would pass as "proved".
    if not PINS_FILE.exists():
        return [f"{PINS_FILE.relative_to(REPO)} is missing; review the SMT models and run --update-pins"]
    pinned = json.loads(PINS_FILE.read_text())
    errs = []
    for key, h in current.items():
        if key not in pinned:
            errs.append(f"{key}: no pin; review the model and run --update-pins")
        elif pinned[key] != h:
            errs.append(f"{key}: source changed since the SMT model was reviewed (pin {pinned[key]}, now {h})")
    return errs


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


# Narrow arithmetic on the lowerer’s one-limb inputs.
JIT_LOWER = "src/jit/lower.zig"

theorem(
    Theorem(
        name="jit_narrow_add_equiv",
        claim="""For zero-extended 64-bit inputs, the low 64-bit sum and its carry form the exact 256-bit sum. The carry flag equals the carry-out bit of the 65-bit sum. A runtime-zero input leaves the other operand unchanged on this arithmetic path.
Assumes the ordinary AArch64 instruction semantics, the lowerer’s narrow-operand register representation, and the caller’s mapping from EVM operators to comparisons or arithmetic.""",
        logic="QF_BV",
        decls="""(declare-const a0 (_ BitVec 64))
(declare-const b0 (_ BitVec 64))
(define-fun a256 () Word ((_ zero_extend 192) a0))
(define-fun b256 () Word ((_ zero_extend 192) b0))
; lower.zig add on narrow operands: adds out0, a0, b0 ; adc out1, xzr, xzr
(define-fun out0 () (_ BitVec 64) (bvadd a0 b0))
(define-fun carry () Bool (bvult out0 a0))
(define-fun out1 () (_ BitVec 64) (ite carry #x0000000000000001 #x0000000000000000))
(define-fun jitResult () Word (concat #x0000000000000000 #x0000000000000000 out1 out0))""",
        hyps=[],
        goal="""(and (= jitResult (bvadd a256 b256))
     (= carry (= ((_ extract 64 64) (bvadd ((_ zero_extend 1) a0) ((_ zero_extend 1) b0))) #b1))
     (=> (= b0 #x0000000000000000) (= jitResult a256))
     (=> (= a0 #x0000000000000000) (= jitResult b256)))""",
        sources=src(JIT_LOWER, "add"),
    )
)

theorem(
    Theorem(
        name="jit_narrow_sub_equiv",
        claim="""For zero-extended 64-bit inputs, the low 64-bit difference and three copies of the borrow fill form the exact 256-bit difference. The fill is all ones precisely when the left operand is smaller. A runtime-zero right input leaves the left operand unchanged on this arithmetic path.
Assumes the ordinary AArch64 instruction semantics, the lowerer’s narrow-operand register representation, and the caller’s mapping from EVM operators to comparisons or arithmetic.""",
        logic="QF_BV",
        decls="""(declare-const a0 (_ BitVec 64))
(declare-const b0 (_ BitVec 64))
(define-fun a256 () Word ((_ zero_extend 192) a0))
(define-fun b256 () Word ((_ zero_extend 192) b0))
; lower.zig sub on narrow operands: subs out0, a0, b0 ; sbcs fill, xzr, xzr
(define-fun out0 () (_ BitVec 64) (bvsub a0 b0))
(define-fun borrow () Bool (bvult a0 b0))
(define-fun fill () (_ BitVec 64) (ite borrow #xffffffffffffffff #x0000000000000000))
(define-fun jitResult () Word (concat fill fill fill out0))""",
        hyps=[],
        goal="""(and (= jitResult (bvsub a256 b256))
     (= (= fill #xffffffffffffffff) (bvult a256 b256))
     (= (= fill #x0000000000000000) (bvuge a256 b256))
     (=> (= b0 #x0000000000000000) (= jitResult a256)))""",
        sources=src(JIT_LOWER, "sub"),
    )
)

theorem(
    Theorem(
        name="jit_narrow_cmp_equiv",
        claim="""For zero-extended 64-bit inputs, unsigned comparison of the low words agrees with full-width unsigned and signed LT/GT, and equality agrees with full-width EQ. Equal low-word values make EQ true, including when both operands have the same value because they share a register.
Assumes the ordinary AArch64 instruction semantics, the lowerer’s narrow-operand register representation, and the caller’s mapping from EVM operators to comparisons or arithmetic.""",
        logic="QF_BV",
        decls="""(declare-const a0 (_ BitVec 64))
(declare-const b0 (_ BitVec 64))
(define-fun a256 () Word ((_ zero_extend 192) a0))
(define-fun b256 () Word ((_ zero_extend 192) b0))
; lower.zig less (x[3] == zr and y[3] == zr => full = false, last = 0, single cmp, cond = .lo)
(define-fun jitLt () Bool (bvult a0 b0))
(define-fun jitGt () Bool (bvult b0 a0))
; Equal low-word values satisfy EQ, including the identical-register case.
(define-fun jitEq () Bool (= a0 b0))""",
        hyps=[],
        goal="""(and (= jitLt (bvult a256 b256))
     (= jitGt (bvugt a256 b256))
     (= jitLt (bvslt a256 b256))
     (= jitGt (bvsgt a256 b256))
     (= jitEq (= a256 b256)))""",
        sources=src(JIT_LOWER, "compare", "less", "equal"),
    )
)



# ---------------------------------------------------------------------------
# Extended formal verification suite: JIT small immediates & power-of-two mul,
# JumpTable Fibonacci hashing & capacity slack, EIP-150/3529/3860/7623
# gas bounds, verified_ops stack/bitmap invariants, SlotStore non-zero count,
# and fused limb comparison properties.
# ---------------------------------------------------------------------------

JIT_OPS = "src/jit/ops.zig"
JUMP_TABLE = "src/preprocessor/dispatch_jump_table.zig"
SLOT_STORE = "src/storage/slot_store.zig"

theorem(
    Theorem(
        name="jit_add_small_equiv",
        claim="""For ALL 256-bit words `a` (4 x 64-bit limbs) and ALL 12-bit immediates `small`
(1 <= small <= 4095, `lower.max_small`): `lower.addSmall` (addsImm on limb 0 followed by
adcs carry propagation across limbs 1..3) equals 256-bit `bvadd(a, zero_extend(small))`.""",
        logic="QF_BV",
        decls="""(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 64))
(declare-const a3 (_ BitVec 64))
(declare-const small (_ BitVec 12))
(define-fun s64 () (_ BitVec 64) ((_ zero_extend 52) small))
(define-fun a256 () Word (concat a3 a2 a1 a0))
(define-fun s256 () Word ((_ zero_extend 192) s64))
; Limb 0: addsImm out0, a0, small
(define-fun sum0 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a0) ((_ zero_extend 1) s64)))
(define-fun out0 () (_ BitVec 64) ((_ extract 63 0) sum0))
(define-fun c0 () (_ BitVec 65) ((_ zero_extend 64) ((_ extract 64 64) sum0)))
; Limb 1: adcs out1, a1, xzr
(define-fun sum1 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a1) c0))
(define-fun out1 () (_ BitVec 64) ((_ extract 63 0) sum1))
(define-fun c1 () (_ BitVec 65) ((_ zero_extend 64) ((_ extract 64 64) sum1)))
; Limb 2: adcs out2, a2, xzr
(define-fun sum2 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a2) c1))
(define-fun out2 () (_ BitVec 64) ((_ extract 63 0) sum2))
(define-fun c2 () (_ BitVec 65) ((_ zero_extend 64) ((_ extract 64 64) sum2)))
; Limb 3: adcs out3, a3, xzr
(define-fun sum3 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a3) c2))
(define-fun out3 () (_ BitVec 64) ((_ extract 63 0) sum3))
(define-fun jitResult () Word (concat out3 out2 out1 out0))""",
        hyps=[("nonzero 12-bit immediate (addSmall precondition)", "(bvugt small #x000)")],
        goal="(= jitResult (bvadd a256 s256))",
        sources=src(JIT_LOWER, "addSmall", "addWith"),
    )
)

theorem(
    Theorem(
        name="jit_sub_small_equiv",
        claim="""For ALL 256-bit words `a` (4 x 64-bit limbs) and ALL 12-bit immediates `small`
(1 <= small <= 4095, `lower.max_small`): `lower.subSmall` (subsImm on limb 0 followed by
sbcs borrow propagation across limbs 1..3) equals 256-bit `bvsub(a, zero_extend(small))`.""",
        logic="QF_BV",
        decls="""(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 64))
(declare-const a3 (_ BitVec 64))
(declare-const small (_ BitVec 12))
(define-fun s64 () (_ BitVec 64) ((_ zero_extend 52) small))
(define-fun a256 () Word (concat a3 a2 a1 a0))
(define-fun s256 () Word ((_ zero_extend 192) s64))
; Limb 0: subsImm out0, a0, small
(define-fun out0 () (_ BitVec 64) (bvsub a0 s64))
(define-fun b0 () (_ BitVec 64) (ite (bvult a0 s64) #x0000000000000001 #x0000000000000000))
; Limb 1: sbcs out1, a1, xzr
(define-fun out1 () (_ BitVec 64) (bvsub a1 b0))
(define-fun b1 () (_ BitVec 64) (ite (bvult a1 b0) #x0000000000000001 #x0000000000000000))
; Limb 2: sbcs out2, a2, xzr
(define-fun out2 () (_ BitVec 64) (bvsub a2 b1))
(define-fun b2 () (_ BitVec 64) (ite (bvult a2 b1) #x0000000000000001 #x0000000000000000))
; Limb 3: sbcs out3, a3, xzr
(define-fun out3 () (_ BitVec 64) (bvsub a3 b2))
(define-fun jitResult () Word (concat out3 out2 out1 out0))""",
        hyps=[("nonzero 12-bit immediate (subSmall precondition)", "(bvugt small #x000)")],
        goal="(= jitResult (bvsub a256 s256))",
        sources=src(JIT_LOWER, "subSmall", "subWith"),
    )
)

theorem(
    Theorem(
        name="jit_power_of_two_mul_shift_equiv",
        claim="""For ALL 256-bit `x` and shift `k < 256`: `ops.powerOfTwo` recognizes
`value != 0 and (value & (value - 1)) == 0`, which holds for `1 << k`, and multiplying
`x * (1 << k)` equals shifting `x << k`.""",
        logic="QF_BV",
        decls=f"""(declare-const x Word)
(declare-const k (_ BitVec 8))
(define-fun kw () Word ((_ zero_extend 248) k))
(define-fun p2 () Word (bvshl {w(1)} kw))
(define-fun isPow2 ((v Word)) Bool (and (not (= v {w(0)})) (= (bvand v (bvsub v {w(1)})) {w(0)})))""",
        hyps=[],
        goal="""(and (isPow2 p2)
     (= (bvmul x p2) (bvshl x kw)))""",
        sources=src(JIT_OPS, "powerOfTwo"),
    )
)

theorem(
    Theorem(
        name="jump_table_fibonacci_slot_bounds",
        claim="""For ALL 32-bit PCs `key` and ALL power-of-two bucket capacities 2^k with k in [2..31]:
JumpTable.slot(key) = (key *% 0x9E3779B1) >> (32 - k) is strictly less than 2^k, and the
shift amount (32 - k) fits in u5 (<= 31).""",
        logic="QF_BV",
        decls="""(declare-const key (_ BitVec 32))
(declare-const k (_ BitVec 32))
(define-fun cap () (_ BitVec 32) (bvshl #x00000001 k))
(define-fun shift () (_ BitVec 32) (bvsub #x00000020 k))
(define-fun idx () (_ BitVec 32) (bvlshr (bvmul key #x9e3779b1) shift))""",
        hyps=[
            ("bucketCapacity returns at least 4 (k >= 2)", "(bvuge k #x00000002)"),
            ("capacity fits in u32 (k <= 31)", "(bvule k #x0000001f)"),
        ],
        goal="""(and (bvult idx cap)
     (bvule shift #x0000001f))""",
        sources=src(JUMP_TABLE, "slot"),
    )
)

theorem(
    Theorem(
        name="jump_table_bucket_capacity_slack",
        claim="""For ALL jumpdest_count n in [1..2^29] and bucket capacity cap = next_pow2(max(n + n/2 + 1, 4)):
cap is a power of two >= 4, cap > n + 1, and 3*n <= 2*cap (leaving at least one third of buckets
unused so linear probing always terminates).""",
        logic="QF_BV",
        decls="""(declare-const n (_ BitVec 64))
(declare-const cap (_ BitVec 64))
(define-fun with_slack () (_ BitVec 64) (bvadd n (bvlshr n #x0000000000000001)))
(define-fun needed0 () (_ BitVec 64) (bvadd with_slack #x0000000000000001))
(define-fun needed () (_ BitVec 64) (ite (bvugt needed0 #x0000000000000004) needed0 #x0000000000000004))""",
        hyps=[
            ("n >= 1", "(bvuge n #x0000000000000001)"),
            ("n <= 2^29", "(bvule n #x0000000020000000)"),
            ("cap is a power of two", "(= (bvand cap (bvsub cap #x0000000000000001)) #x0000000000000000)"),
            ("cap >= needed", "(bvuge cap needed)"),
            ("cap < 2 * needed (smallest power of two >= needed)", "(bvult cap (bvshl needed #x0000000000000001))"),
        ],
        goal="""(and (bvuge cap #x0000000000000004)
     (bvugt cap (bvadd n #x0000000000000001))
     (bvule (bvmul n #x0000000000000003) (bvmul cap #x0000000000000002)))""",
        sources=src(JUMP_TABLE, "bucketCapacityChecked"),
    )
)

theorem(
    Theorem(
        name="eip150_all_but_one_64th_bounds",
        claim="""For ALL non-negative integers g1, g2: EIP-150 63/64th forwarding `g - floor(g / 64)`
never underflows, is <= g, is strictly < g for g >= 64, and is monotone.""",
        logic="QF_NIA",
        solver="z3",
        decls="""(declare-const g1 Int)
(declare-const g2 Int)
(define-fun f ((g Int)) Int (- g (div g 64)))""",
        hyps=[
            ("g1 >= 0", "(>= g1 0)"),
            ("g2 >= 0", "(>= g2 0)"),
        ],
        goal="""(and (>= (f g1) 0)
     (<= (f g1) g1)
     (=> (>= g1 64) (< (f g1) g1))
     (=> (<= g1 g2) (<= (f g1) (f g2))))""",
        sources=[],
    )
)

theorem(
    Theorem(
        name="eip3529_refund_cap_bounds",
        claim="""For ALL u64 gas_used and refund: EIP-3529 effective refund `min(refund, gas_used / 5)`
never exceeds gas_used, never underflows `gas_used - effective`, and leaves strictly positive
net gas whenever `gas_used > 0`.""",
        logic="QF_BV",
        decls="""(declare-const gas_used (_ BitVec 64))
(declare-const refund (_ BitVec 64))
(define-fun cap () (_ BitVec 64) (bvudiv gas_used #x0000000000000005))
(define-fun eff () (_ BitVec 64) (ite (bvult refund cap) refund cap))
(define-fun net () (_ BitVec 64) (bvsub gas_used eff))""",
        hyps=[],
        goal="""(and (bvule eff refund)
     (bvule eff cap)
     (bvule eff gas_used)
     (=> (bvugt gas_used #x0000000000000000) (bvugt net #x0000000000000000)))""",
        sources=[],
    )
)

theorem(
    Theorem(
        name="eip3860_initcode_word_gas_equiv",
        claim="""For ALL initcode byte lengths len1, len2 <= 2^32 - 32: Bytecode.calculateInitcodeGas
computes `2 * ceil(len / 32)` without u64 overflow, is monotone, and is <= 3072 for EIP-3860
49152-byte max initcode size.""",
        logic="QF_BV",
        decls="""(declare-const l1 (_ BitVec 64))
(declare-const l2 (_ BitVec 64))
(define-fun initGas ((n (_ BitVec 64))) (_ BitVec 64)
  (bvmul (bvudiv (bvadd n #x000000000000001f) #x0000000000000020) #x0000000000000002))
(define-fun ceilWords ((n (_ BitVec 64))) (_ BitVec 64)
  (ite (= n #x0000000000000000) #x0000000000000000
    (bvadd (bvudiv (bvsub n #x0000000000000001) #x0000000000000020) #x0000000000000001)))""",
        hyps=[
            ("l1 <= 2^32 - 32", "(bvule l1 #x00000000ffffffe0)"),
            ("l2 <= 2^32 - 32", "(bvule l2 #x00000000ffffffe0)"),
        ],
        goal="""(and (= (initGas l1) (bvmul (ceilWords l1) #x0000000000000002))
     (=> (bvule l1 l2) (bvule (initGas l1) (initGas l2)))
     (=> (bvule l1 #x000000000000c000) (bvule (initGas l1) #x0000000000000c00)))""",
        sources=src(BYTECODE, "calculateInitcodeGas"),
    )
)

theorem(
    Theorem(
        name="eip7623_calldata_floor_gas_bounds",
        claim="""For ALL calldata byte counts (z, nz) <= 2^28: EIP-7623 floor gas
`21000 + 10 * (z + 4 * nz)` never overflows u64, is always >= `21000 + 4*z + 16*nz`,
and is monotone in both zero and non-zero byte counts.""",
        logic="QF_BV",
        decls="""(declare-const z1_28 (_ BitVec 28))
(declare-const nz1_28 (_ BitVec 28))
(declare-const z2_28 (_ BitVec 28))
(declare-const nz2_28 (_ BitVec 28))
(define-fun z1 () (_ BitVec 64) ((_ zero_extend 36) z1_28))
(define-fun nz1 () (_ BitVec 64) ((_ zero_extend 36) nz1_28))
(define-fun z2 () (_ BitVec 64) ((_ zero_extend 36) z2_28))
(define-fun nz2 () (_ BitVec 64) ((_ zero_extend 36) nz2_28))
(define-fun mul10 ((x (_ BitVec 64))) (_ BitVec 64)
  (bvadd (bvshl x #x0000000000000003) (bvshl x #x0000000000000001)))
(define-fun tokens ((z (_ BitVec 64)) (nz (_ BitVec 64))) (_ BitVec 64)
  (bvadd z (bvshl nz #x0000000000000002)))
(define-fun floorGas ((z (_ BitVec 64)) (nz (_ BitVec 64))) (_ BitVec 64)
  (bvadd #x0000000000005208 (mul10 (tokens z nz))))
(define-fun stdGas ((z (_ BitVec 64)) (nz (_ BitVec 64))) (_ BitVec 64)
  (bvadd #x0000000000005208 (bvadd (bvshl z #x0000000000000002) (bvshl nz #x0000000000000004))))""",
        hyps=[],
        goal="""(and (bvuge (floorGas z1 nz1) (stdGas z1 nz1))
     (bvuge (floorGas z1 nz1) #x0000000000005208)
     (=> (and (bvule z1 z2) (bvule nz1 nz2))
         (bvule (floorGas z1 nz1) (floorGas z2 nz2))))""",
        sources=[],
    )
)

theorem(
    Theorem(
        name="verified_ops_stack_push_add_top",
        claim="""For ALL 256-bit (top, imm): verified_ops.stackPushAddTop computes `imm +% top`,
which is commutative with `top +% imm` and cancels with `bvsub(_, imm)`.""",
        logic="QF_BV",
        decls="""(declare-const top Word)
(declare-const imm Word)
(define-fun res () Word (bvadd imm top))""",
        hyps=[],
        goal="""(and (= res (bvadd top imm))
     (= (bvsub res imm) top))""",
        sources=src(VERIFIED_OPS, "stackPushAddTop"),
    )
)

theorem(
    Theorem(
        name="verified_ops_stack_push_sub_top",
        claim="""For ALL 256-bit (top, imm): verified_ops.stackPushSubTop computes `imm -% top`
(matching EVM stack order where PUSH puts `imm` on top) and is an involution for fixed `imm`.""",
        logic="QF_BV",
        decls="""(declare-const top Word)
(declare-const imm Word)
(define-fun subTop ((t Word) (c Word)) Word (bvsub c t))""",
        hyps=[],
        goal="""(and (= (subTop (subTop top imm) imm) top)
     (= (subTop top top) #x0000000000000000000000000000000000000000000000000000000000000000))""",
        sources=src(VERIFIED_OPS, "stackPushSubTop"),
    )
)

theorem(
    Theorem(
        name="verified_ops_stack_push_mul_top",
        claim="""For ALL 256-bit (top, imm): verified_ops.stackPushMulTop computes `imm *% top`
with identity 1 and annihilator 0.""",
        logic="QF_BV",
        decls=f"""(declare-const top Word)
(declare-const imm Word)
(define-fun mulTop ((t Word) (c Word)) Word (bvmul c t))""",
        hyps=[],
        goal=f"""(and (= (mulTop top imm) (bvmul top imm))
     (= (mulTop top {w(1)}) top)
     (= (mulTop top {w(0)}) {w(0)}))""",
        sources=src(VERIFIED_OPS, "stackPushMulTop"),
    )
)

theorem(
    Theorem(
        name="verified_ops_stack_push_and_top",
        claim="""For ALL 256-bit (top, imm): verified_ops.stackPushAndTop is commutative,
idempotent when applied twice with the same mask, and absorbs 0 and all-ones.""",
        logic="QF_BV",
        decls=f"""(declare-const top Word)
(declare-const imm Word)
(define-fun andTop ((t Word) (c Word)) Word (bvand c t))""",
        hyps=[],
        goal=f"""(and (= (andTop top imm) (bvand top imm))
     (= (andTop (andTop top imm) imm) (andTop top imm))
     (= (andTop top {w(0)}) {w(0)})
     (= (andTop top {ONES256}) top))""",
        sources=src(VERIFIED_OPS, "stackPushAndTop"),
    )
)

theorem(
    Theorem(
        name="verified_ops_stack_push_xor_top",
        claim="""For ALL 256-bit (top, imm): verified_ops.stackPushXorTop is commutative,
self-inverse (applying twice restores `top`), and cancels `top ^ top == 0`.""",
        logic="QF_BV",
        decls=f"""(declare-const top Word)
(declare-const imm Word)
(define-fun xorTop ((t Word) (c Word)) Word (bvxor c t))""",
        hyps=[],
        goal=f"""(and (= (xorTop top imm) (bvxor top imm))
     (= (xorTop (xorTop top imm) imm) top)
     (= (xorTop top top) {w(0)}))""",
        sources=src(VERIFIED_OPS, "stackPushXorTop"),
    )
)

theorem(
    Theorem(
        name="verified_ops_stack_swap1_involution",
        claim="""For ALL 256-bit (a, b): applying verified_ops.stackSwap1Top twice restores
both stack slots `(a, b)` identically.""",
        logic="QF_BV",
        decls="""(declare-const a Word)
(declare-const b Word)
(define-fun swap0 ((x Word) (y Word)) Word y)
(define-fun swap1 ((x Word) (y Word)) Word x)""",
        hyps=[],
        goal="""(and (= (swap0 (swap0 a b) (swap1 a b)) a)
     (= (swap1 (swap0 a b) (swap1 a b)) b))""",
        sources=src(VERIFIED_OPS, "stackSwap1Top"),
    )
)

theorem(
    Theorem(
        name="verified_ops_slot_bitmap_full_word_exact",
        claim="""For ALL u64 slot_count <= 2^58, word_index <= 2^50, and bit index b in [0..63]:
bit b of `slotBitmapFullWord(slot_count, word_index)` is 1 iff `word_index * 64 + b < slot_count`.""",
        logic="QF_BV",
        decls="""(declare-const slot_count (_ BitVec 64))
(declare-const word_index (_ BitVec 64))
(declare-const b (_ BitVec 6))
(define-fun b64 () (_ BitVec 64) ((_ zero_extend 58) b))
(define-fun first () (_ BitVec 64) (bvmul word_index #x0000000000000040))
(define-fun in_word () (_ BitVec 64) (bvsub slot_count first))
(define-fun fullWord () (_ BitVec 64)
  (ite (bvule slot_count first) #x0000000000000000
  (ite (bvuge in_word #x0000000000000040) #xffffffffffffffff
    (bvsub (bvshl #x0000000000000001 in_word) #x0000000000000001))))
(define-fun bitSet () Bool (not (= (bvand fullWord (bvshl #x0000000000000001 b64)) #x0000000000000000)))""",
        hyps=[
            ("word_index * 64 does not overflow", "(bvule word_index #x0003ffffffffffff)"),
            ("slot_count fits without overflow", "(bvule slot_count #x03ffffffffffffff)"),
        ],
        goal="(= bitSet (bvult (bvadd first b64) slot_count))",
        sources=src(VERIFIED_OPS, "slotBitmapFullWord"),
    )
)

theorem(
    Theorem(
        name="verified_ops_slot_bitmap_take_release",
        claim="""For ALL u64 words and slot indices s1, s2: slotBitmapTake clears only bit `s1 % 64`,
slotBitmapRelease sets only bit `s1 % 64`, distinct bits mod 64 do not interfere, and take/release
are idempotent.""",
        logic="QF_BV",
        decls="""(declare-const word (_ BitVec 64))
(declare-const s1 (_ BitVec 6))
(declare-const s2 (_ BitVec 6))
(define-fun mask ((s (_ BitVec 6))) (_ BitVec 64) (bvshl #x0000000000000001 ((_ zero_extend 58) s)))
(define-fun take ((w (_ BitVec 64)) (s (_ BitVec 6))) (_ BitVec 64) (bvand w (bvnot (mask s))))
(define-fun release ((w (_ BitVec 64)) (s (_ BitVec 6))) (_ BitVec 64) (bvor w (mask s)))""",
        hyps=[],
        goal="""(and (= (bvand (take word s1) (mask s1)) #x0000000000000000)
     (= (bvand (release word s1) (mask s1)) (mask s1))
     (= (take (take word s1) s1) (take word s1))
     (= (release (release word s1) s1) (release word s1))
     (=> (not (= s1 s2))
         (and (= (bvand (take word s1) (mask s2)) (bvand word (mask s2)))
              (= (bvand (release word s1) (mask s2)) (bvand word (mask s2))))))""",
        sources=src(VERIFIED_OPS, "slotBitmapMask", "slotBitmapTake", "slotBitmapRelease"),
    )
)

theorem(
    Theorem(
        name="fused_limb_eq_equiv",
        claim="""For ALL 256-bit (top, second): fused_limb_ops.eqLimbs equals 256-bit equality,
is reflexive, and is symmetric.""",
        logic="QF_BV",
        decls="""(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const t2 (_ BitVec 64))
(declare-const t3 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(define-fun top () Word (concat t3 t2 t1 t0))
(define-fun sec () Word (concat s3 s2 s1 s0))
(define-fun eqLimbs ((a0 (_ BitVec 64)) (a1 (_ BitVec 64)) (a2 (_ BitVec 64)) (a3 (_ BitVec 64))
                     (b0 (_ BitVec 64)) (b1 (_ BitVec 64)) (b2 (_ BitVec 64)) (b3 (_ BitVec 64))) Bool
  (= (bvor (bvor (bvxor a0 b0) (bvxor a1 b1)) (bvor (bvxor a2 b2) (bvxor a3 b3))) #x0000000000000000))""",
        hyps=[],
        goal="""(and (= (eqLimbs t0 t1 t2 t3 s0 s1 s2 s3) (= top sec))
     (eqLimbs t0 t1 t2 t3 t0 t1 t2 t3)
     (= (eqLimbs t0 t1 t2 t3 s0 s1 s2 s3) (eqLimbs s0 s1 s2 s3 t0 t1 t2 t3)))""",
        sources=src(FUSED_LIMB_OPS, "eqLimbs"),
    )
)

theorem(
    Theorem(
        name="fused_limb_lt_strict_order",
        claim="""For ALL 256-bit (top, second): fused_limb_ops.ltLimbs equals 256-bit unsigned
`bvult`, is irreflexive, and is asymmetric (never both lt(a,b) and lt(b,a)).""",
        logic="QF_BV",
        decls="""(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const t2 (_ BitVec 64))
(declare-const t3 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(define-fun top () Word (concat t3 t2 t1 t0))
(define-fun sec () Word (concat s3 s2 s1 s0))
(define-fun subBorrow ((x (_ BitVec 64)) (y (_ BitVec 64)) (bin (_ BitVec 64))) (_ BitVec 64)
  (let ((d0 (bvsub x y)))
  (let ((b0 (bvult x y)))
  (let ((b1 (bvult d0 bin)))
    (ite (or b0 b1) #x0000000000000001 #x0000000000000000)))))
(define-fun ltLimbs ((a0 (_ BitVec 64)) (a1 (_ BitVec 64)) (a2 (_ BitVec 64)) (a3 (_ BitVec 64))
                     (b0 (_ BitVec 64)) (b1 (_ BitVec 64)) (b2 (_ BitVec 64)) (b3 (_ BitVec 64))) Bool
  (let ((c0 (subBorrow a0 b0 #x0000000000000000)))
  (let ((c1 (subBorrow a1 b1 c0)))
  (let ((c2 (subBorrow a2 b2 c1)))
  (let ((c3 (subBorrow a3 b3 c2)))
    (= c3 #x0000000000000001))))))""",
        hyps=[],
        goal="""(and (= (ltLimbs t0 t1 t2 t3 s0 s1 s2 s3) (bvult top sec))
     (not (ltLimbs t0 t1 t2 t3 t0 t1 t2 t3))
     (not (and (ltLimbs t0 t1 t2 t3 s0 s1 s2 s3) (ltLimbs s0 s1 s2 s3 t0 t1 t2 t3))))""",
        sources=src(FUSED_LIMB_OPS, "ltLimbs"),
    )
)

theorem(
    Theorem(
        name="slot_store_nonzero_adjust_inverse",
        claim="""For ALL u64 non_zero counts (< 2^64 - 1) and ALL 256-bit (before, after):
if `before != 0` implies `non_zero >= 1`, then SlotStore.adjustNonZero transitioning
`before -> after` never overflows/underflows, and restoring `after -> before` recovers the
exact original `non_zero` count.""",
        logic="QF_BV",
        decls=f"""(declare-const count (_ BitVec 64))
(declare-const before Word)
(declare-const after Word)
(define-fun adjust ((c (_ BitVec 64)) (b Word) (a Word)) (_ BitVec 64)
  (ite (= (= b {w(0)}) (= a {w(0)})) c
  (ite (not (= a {w(0)})) (bvadd c #x0000000000000001)
    (bvsub c #x0000000000000001))))""",
        hyps=[
            ("count cannot overflow on +1", "(bvult count #xffffffffffffffff)"),
            ("invariant: a held non-zero slot means count >= 1", f"(=> (not (= before {w(0)})) (bvuge count #x0000000000000001))"),
        ],
        goal="""(and (= (adjust (adjust count before after) after before) count)
     (=> (not (= after #x0000000000000000000000000000000000000000000000000000000000000000))
         (bvuge (adjust count before after) #x0000000000000001)))""",
        sources=src(SLOT_STORE, "adjustNonZero"),
    )
)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--solver", choices=["auto", "bitwuzla", "z3", "both"], default="auto")
    ap.add_argument("--only", default="", help="regex; run only matching theorems")
    ap.add_argument("--timeout", type=int, default=60, help="per-query solver timeout in seconds")
    ap.add_argument("--jobs", type=int, default=0, help="parallel solver processes (default: CPU count)")
    ap.add_argument("--no-vacuity", action="store_true", help="skip hypothesis consistency checks")
    ap.add_argument("--strict-audit", action="store_true", help="treat opcode audit warnings as failures")
    ap.add_argument("--update-pins", action="store_true", help="re-pin modeled Zig sources after review")
    ap.add_argument("--emit-only", action="store_true", help="write .smt2 files without solving")
    ap.add_argument("--list", action="store_true", help="list theorems and exit")
    args = ap.parse_args()

    if args.list:
        for t in THEOREMS:
            print(f"{t.name:44s} {t.logic}" + (f"  [{t.solver}]" if t.solver else ""))
        print("opcode_table_audit")
        return 0

    t_start = time.monotonic()
    failures: List[str] = []

    fallback: Optional[str] = None
    if args.solver == "auto":
        solvers = ["bitwuzla"] if shutil.which("bitwuzla") else ["z3"] if shutil.which("z3") else []
        # Neither solver dominates (Bitwuzla: memory gas in minutes; Z3: SDIV/SMOD
        # in seconds). Retry only non-definitive answers with the other solver.
        if solvers == ["bitwuzla"] and shutil.which("z3"):
            fallback = "z3"
    elif args.solver == "both":
        solvers = ["bitwuzla", "z3"]
    else:
        solvers = [args.solver]
    pinned_solvers = sorted({t.solver for t in THEOREMS if t.solver and re.search(args.only, t.name)})
    missing = [s for s in list(solvers) + pinned_solvers if not shutil.which(s)]
    if not solvers or missing:
        print(f"error: solver not found on PATH: {missing or 'bitwuzla/z3'}", file=sys.stderr)
        return 2

    selected = [t for t in THEOREMS if re.search(args.only, t.name)]
    PROOFS.mkdir(exist_ok=True)
    (PROOFS / "vacuity").mkdir(exist_ok=True)
    for stale in list(PROOFS.glob("*.smt2")) + list((PROOFS / "vacuity").glob("*.smt2")):
        stale.unlink()

    jobs: List[Job] = []
    for t in selected:
        if t.structural_error:
            failures.append(f"{t.name}: {t.structural_error}")
        p = PROOFS / f"{t.name}.smt2"
        p.write_text(t.render(vacuity=False))
        jobs.append(Job(t.name, "proof", p, "unsat", t.timeout, t.solver))
        if t.hyps and not args.no_vacuity:
            v = PROOFS / "vacuity" / f"{t.name}.smt2"
            v.write_text(t.render(vacuity=True))
            jobs.append(Job(t.name, "vacuity", v, "sat", t.timeout, t.solver))

    pin_errors = check_pins(args.update_pins)
    failures.extend(f"model pin: {e}" for e in pin_errors)

    print(f"Guillotine SMT suite: {len(selected)} theorems, {len(jobs)} queries, solver(s): {', '.join(solvers)}")
    print(f"proof files: {PROOFS.relative_to(REPO)}/")
    if args.emit_only:
        return 1 if failures else 0

    outcomes: List[Outcome] = []
    workers = args.jobs or max(2, (os_cpu() or 4))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futs = [
            pool.submit(run_solver, s, j, max(args.timeout, j.timeout))
            for j in jobs
            for s in ([j.solver] if j.solver else solvers)
        ]
        for fut in futs:
            outcomes.append(fut.result())
        if fallback:
            retry = [i for i, o in enumerate(outcomes) if o.answer not in ("sat", "unsat")]
            retried = [pool.submit(run_solver, fallback, outcomes[i].job, max(args.timeout, outcomes[i].job.timeout)) for i in retry]
            for i, fut in zip(retry, retried):
                outcomes[i] = fut.result()

    by_theorem: Dict[str, List[Outcome]] = {}
    for o in outcomes:
        by_theorem.setdefault(o.job.theorem, []).append(o)

    print()
    print(f"{'theorem':44s} {'result':8s} {'vacuity':8s} {'time':>7s}")
    print("-" * 70)
    for t in selected:
        os_ = by_theorem.get(t.name, [])
        proof = [o for o in os_ if o.job.kind == "proof"]
        vac = [o for o in os_ if o.job.kind == "vacuity"]
        ok_proof = all(o.answer == "unsat" for o in proof) and not t.structural_error
        ok_vac = all(o.answer == "sat" for o in vac)
        res = "unsat" if ok_proof else "/".join(sorted({o.answer for o in proof})) or "skipped"
        if t.structural_error:
            res = "STRUCT"
        vres = "n/a" if not vac else ("sat" if ok_vac else "/".join(sorted({o.answer for o in vac})))
        secs = max((o.seconds for o in os_), default=0.0)
        mark = "PASS" if ok_proof and ok_vac else "FAIL"
        print(f"{t.name:44s} {res:8s} {vres:8s} {secs:6.2f}s  {mark}")
        for o in proof:
            if o.answer != "unsat":
                failures.append(f"{t.name} [{o.solver}]: expected unsat, got {o.answer}")
                if o.detail:
                    failures.append("  counterexample / output:\n    " + o.detail.replace("\n", "\n    "))
        for o in vac:
            if o.answer != "sat":
                failures.append(f"{t.name} vacuity [{o.solver}]: hypotheses gave {o.answer}, expected sat")
                if o.detail:
                    failures.append("  output:\n    " + o.detail.replace("\n", "\n    "))

    errors, warnings, notes = audit_opcode_table()
    audit_ok = not errors and not (args.strict_audit and warnings)
    print(f"{'opcode_table_audit':44s} {'errors=' + str(len(errors)):8s} {'warn=' + str(len(warnings)):8s} {'':>7s}  {'PASS' if audit_ok else 'FAIL'}")
    for e in errors:
        print(f"  ERROR {e}")
        failures.append(f"opcode_table_audit: {e}")
    for wmsg in warnings:
        print(f"  WARN  {wmsg}")
        if args.strict_audit:
            failures.append(f"opcode_table_audit (strict): {wmsg}")
    for nmsg in notes:
        print(f"  NOTE  {nmsg}")

    total = time.monotonic() - t_start
    print("-" * 70)
    if failures:
        print(f"FAILED ({len(failures)} problem(s)) in {total:.2f}s")
        for f in failures:
            print(f"  - {f}")
        return 1
    print(f"ALL {len(selected)} THEOREMS PROVED (unsat) and opcode audit clean in {total:.2f}s")
    return 0


def os_cpu() -> Optional[int]:
    import os

    return os.cpu_count()


if __name__ == "__main__":
    sys.exit(main())
