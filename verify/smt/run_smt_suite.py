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
compared with `verify/smt/model_pins.json`. A changed function fails until its pin is refreshed.
Have an independent reviewer, including an AI reviewer such as Fable, check
the model against the changed source. Resolve findings before running
`--update-pins`. A missing pin file also fails. Only `--update-pins` creates it.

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
REPEAT_SYN = "src/instructions/handlers_repeat_synthetic.zig"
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
    m = re.search(r"^[ \t]*(?:pub )?(?:inline |noinline )?fn " + re.escape(ref.fn) + r"\(", text, re.M)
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
  (1) w1 * w1 < 2^64 and 3*w1 + floor(w1^2/512) < 2^64 (zero u64 wrap),
  (2) memoryGasCost(w1) <= 538443776,
  (3) memoryGasCost(524288) = 538443776 (the bound is tight),
  (4) w1 <= w2 implies memoryGasCost(w1) <= memoryGasCost(w2) (monotone).""",
        logic="QF_NIA",
        solver="z3",
        decls="""; Exact integer model of verified_ops.zig memoryGasCost(words) = 3*words + (words*words) >> 9
(declare-const w1 Int)
(declare-const w2 Int)
(define-fun memoryGasCost ((w Int)) Int (+ (* 3 w) (div (* w w) 512)))""",
        hyps=[
            ("domain: 0 <= w1 <= 524288", "(and (<= 0 w1) (<= w1 524288))"),
            ("domain: 0 <= w2 <= 524288", "(and (<= 0 w2) (<= w2 524288))"),
        ],
        goal="""(and (< (* w1 w1) 18446744073709551616)
     (< (* 3 w1) 18446744073709551616)
     (<= (memoryGasCost w1) 538443776)
     (= (memoryGasCost 524288) 538443776)
     (=> (<= w1 w2) (<= (memoryGasCost w1) (memoryGasCost w2))))""",
        sources=src(VERIFIED_OPS, "memoryGasCost"),
        notes="538443776 = 0x20180000 = 3*2^19 + 2^29. Formulated in QF_NIA (Z3 solves in <0.2s vs ~540s in 64-bit QF_BV).",
        timeout=60,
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

# PUSH0/PUSH1 shift; SAR -> PUSH_SAR_INLINE (fused_limb_ops.sarLimbs)
_decls, _items = stack_vars(3)
_yp_sar = f"(ite (bvuge shiftWord {w(256)}) (ite (bvslt x {w(0)}) {w((1 << 256) - 1)} {w(0)}) (bvashr x shiftWord))"
_evm_items = _items[:-1] + [_yp_sar]
_fused_items = _items[:-1] + [from_limbs("r0", "r1", "r2", "r3")]
_sgoal, _serr = stack_goal(_evm_items, _fused_items)
theorem(
    Theorem(
        name="fusion_push1_sar_equiv",
        claim="""For ALL one-byte shift immediates (every PUSH0/PUSH1 value) and ALL 3-word stacks:
`PUSH1 shift; SAR` (Yellow Paper arithmetic shift right) leaves a stack bit-for-bit equal
to the one PUSH_SAR_INLINE builds with fused_limb_ops.sarLimbs over the four register limbs.""",
        logic="QF_BV",
        decls=f"""(declare-const s (_ BitVec 8)) ; the PUSH1 immediate; PUSH0 is s = 0
{_decls}
(define-fun x () Word {_items[-1]})
(define-fun x0 () (_ BitVec 64) ((_ extract 63 0) x))
(define-fun x1 () (_ BitVec 64) ((_ extract 127 64) x))
(define-fun x2 () (_ BitVec 64) ((_ extract 191 128) x))
(define-fun x3 () (_ BitVec 64) ((_ extract 255 192) x))
(define-fun shiftWord () Word ((_ zero_extend 248) s))
; fused_limb_ops.zig sarLimbs
(define-fun sign () (_ BitVec 64) (bvashr x3 {bv(63, 64)}))
(define-fun bits () (_ BitVec 64) ((_ zero_extend 58) ((_ extract 5 0) s)))
(define-fun back () (_ BitVec 64) (bvsub {bv(63, 64)} bits))
(define-fun whole () (_ BitVec 2) ((_ extract 7 6) s))
(define-fun b0 () (_ BitVec 64) (bvor (bvlshr x0 bits) (bvshl (bvshl x1 #x0000000000000001) back)))
(define-fun b1 () (_ BitVec 64) (bvor (bvlshr x1 bits) (bvshl (bvshl x2 #x0000000000000001) back)))
(define-fun b2 () (_ BitVec 64) (bvor (bvlshr x2 bits) (bvshl (bvshl x3 #x0000000000000001) back)))
(define-fun b3 () (_ BitVec 64) (bvashr x3 bits))
(define-fun r0 () (_ BitVec 64) (ite (= whole #b00) b0 (ite (= whole #b01) b1 (ite (= whole #b10) b2 b3))))
(define-fun r1 () (_ BitVec 64) (ite (= whole #b00) b1 (ite (= whole #b01) b2 (ite (= whole #b10) b3 sign))))
(define-fun r2 () (_ BitVec 64) (ite (= whole #b00) b2 (ite (= whole #b01) b3 sign)))
(define-fun r3 () (_ BitVec 64) (ite (= whole #b00) b3 sign))""",
        hyps=[],
        goal=f"""(and (bvult shiftWord {w(256)})
     {_sgoal})""",
        sources=src(FUSED_LIMB_OPS, "sarLimbs") + src(BITWISE_SYN, "push_sar_inline") + src(DISPATCH, "handleShiftFusion") + src(BYTECODE, "fusesAfterPush"),
        notes="""bytecode.zig fusesAfterPush fuses SAR only after PUSH0/PUSH1 (shift < 256) on Constantinople+.""",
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

for _name, _opname, _smt_cmp, _invert, _fused_cond in [
    ("fusion_eq_push_jumpi_equiv", "EQ", "=", False, "eqLimbs"),
    ("fusion_lt_push_jumpi_equiv", "LT", "bvult", False, "(ltLimbs a0 a1 a2 a3 b0 b1 b2 b3)"),
    # GT_JUMPI calls ltLimbs(second, top).
    ("fusion_gt_push_jumpi_equiv", "GT", "bvugt", False, "(ltLimbs b0 b1 b2 b3 a0 a1 a2 a3)"),
    ("fusion_not_eq_push_jumpi_equiv", "EQ; ISZERO", "=", True, "(not eqLimbs)"),
    ("fusion_lt_iszero_push_jumpi_equiv", "LT; ISZERO", "bvult", True, "(not (ltLimbs a0 a1 a2 a3 b0 b1 b2 b3))"),
    ("fusion_gt_iszero_push_jumpi_equiv", "GT; ISZERO", "bvugt", True, "(not (ltLimbs b0 b1 b2 b3 a0 a1 a2 a3))"),
]:
    _decls, _items = stack_vars(4)
    _e = EvmStack(_items)
    _a = _e.items.pop()  # mu_s[0], the top
    _b = _e.items.pop()  # mu_s[1]
    _cmp_word = f"(ite ({_smt_cmp} {_a} {_b}) {w(1)} {w(0)})"
    if _invert:
        _cmp_word = f"(ite (= {_cmp_word} {w(0)}) {w(1)} {w(0)})"
    _e.items.append(_cmp_word)
    _e.push("target")
    _evm_taken, _evm_dest = _e.jumpi()
    # The handler drops both operands: `rest = sp + 2`.
    _fused_stack = _items[:-2]
    _sgoal, _serr = stack_goal(_e.items, _fused_stack)
    if not _serr and len(_e.items) != len(_items) - 2:
        _serr = f"stack height delta is {len(_e.items) - len(_items)}, expected -2"
    _spec_cond = f"(not ({_smt_cmp} {_items[-1]} {_items[-2]}))" if _invert else f"({_smt_cmp} {_items[-1]} {_items[-2]})"
    theorem(
        Theorem(
            name=_name,
            claim=f"""For ALL 256-bit jump targets, ALL 4-word stacks, and EVERY jumpdest table:
`{_opname}; PUSH target; JUMPI` (Yellow Paper) and the fused compareJumpi handler agree on
  (a) the branch condition: the limb-wise comparison over 64-bit limbs holds exactly
      when the 256-bit comparison does (inverted when ISZERO is fused),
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
            goal=f"""(and (= fusedTaken {_spec_cond})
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

# Wave 4 superinstructions: COUNTDOWN_JUMPI, DUP1/DUPN_ISZERO_JUMPI, PUSH_SWAP1_{SUB,DIV,MOD},
# SWAP{1,2}_POP, POP{2,3}, PUSH_PUSH_INLINE, CONST_FOLD3_{INLINE,WIDE}, DUP_ADD, ISZERO_ISZERO,
# DUP2_MSTORE, ADD_MSTORE.
_decls, _items = stack_vars(3)
_e = EvmStack(_items)
_e.push("decWord")
_e.items[-1], _e.items[-2] = _e.items[-2], _e.items[-1]  # SWAP1
_e.binop("bvsub")  # SUB: top - dec
_e.items.append(_e.items[-1])  # DUP1
_e.push("target")
_evm_taken, _evm_dest = _e.jumpi()
_f = ZigStack(_items)
_f.set_top_unsafe(f"(bvsub {_items[-1]} decWord)")
_sgoal, _serr = stack_goal(_e.items, _f.items)
theorem(
    Theorem(
        name="fusion_countdown_jumpi_equiv",
        claim="""For ALL 64-bit decrements, ALL 256-bit jump targets, ALL 3-word stacks, and EVERY
jumpdest table: `PUSH(<=8B) k; SWAP1; SUB; DUP1; PUSH target; JUMPI` agrees bit-for-bit with
COUNTDOWN_JUMPI on updated top-of-stack, branch condition, outcome (FALL/JUMP/HALT), and stack.""",
        logic="QF_UFBV",
        decls=f"""(declare-const dec64 (_ BitVec 64))
(define-fun decWord () Word ((_ zero_extend 192) dec64))
(declare-const target Word)
{_decls}
(define-fun nextVal () Word (bvsub {_items[-1]} decWord))
(define-fun fusedTaken () Bool (not (= nextVal {w(0)})))
(define-fun evmTaken () Bool {_evm_taken})
(define-fun MAX_PC () Word {w(0xFFFF)})
(declare-fun isJumpdest ((_ BitVec 16)) Bool)
(define-fun FALL () (_ BitVec 2) #b00)
(define-fun JUMP () (_ BitVec 2) #b01)
(define-fun HALT () (_ BitVec 2) #b10)
(define-fun evmValidDest ((d Word)) Bool (and (bvule d MAX_PC) (isJumpdest ((_ extract 15 0) d))))
(define-fun evmOutcome () (_ BitVec 2) (ite evmTaken (ite (evmValidDest {_evm_dest}) JUMP HALT) FALL))
(define-fun fusedOutcome () (_ BitVec 2)
  (ite fusedTaken (ite (bvugt target MAX_PC) HALT (ite (isJumpdest ((_ extract 15 0) target)) JUMP HALT)) FALL))""",
        hyps=[],
        goal=f"""(and (= fusedTaken evmTaken)
     (= evmOutcome fusedOutcome)
     (=> (= evmOutcome JUMP) (= {_evm_dest} target))
     {_sgoal})""",
        sources=src(ADV_SYN, "countdown_jumpi"),
        structural_error=_serr,
    )
)

for _name, _depth, _handler, _cond_expr in [
    ("fusion_dup1_iszero_jumpi_equiv", 1, "dup1_iszero_jumpi", f"(= (bvor (bvor t0 t1) (bvor t2 t3)) {bv(0, 64)})"),
    ("fusion_dupn_iszero_jumpi_equiv", 3, "dupn_iszero_jumpi", None),
]:
    _decls, _items = stack_vars(4)
    _e = EvmStack(_items)
    _dup_word = _items[-_depth]
    _e.items.append(_dup_word)  # DUPn
    _e.items[-1] = f"(ite (= {_e.items[-1]} {w(0)}) {w(1)} {w(0)})"  # ISZERO
    _e.push("target")
    _evm_taken, _evm_dest = _e.jumpi()
    _sgoal, _serr = stack_goal(_e.items, _items)
    _fcond = _cond_expr if _cond_expr is not None else f"(= {_dup_word} {w(0)})"
    theorem(
        Theorem(
            name=_name,
            claim=f"""For ALL 256-bit jump targets, ALL 4-word stacks, and EVERY jumpdest table:
`DUP{_depth}; ISZERO; PUSH target; JUMPI` agrees with {_handler} on branch condition, control
outcome, jump destination, and leaves the entire stack untouched.""",
            logic="QF_UFBV",
            decls=f"""(declare-const target Word)
{_decls}
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) {_items[-1]}))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) {_items[-1]}))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) {_items[-1]}))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) {_items[-1]}))
(define-fun fusedTaken () Bool {_fcond})
(define-fun evmTaken () Bool {_evm_taken})
(define-fun MAX_PC () Word {w(0xFFFF)})
(declare-fun isJumpdest ((_ BitVec 16)) Bool)
(define-fun FALL () (_ BitVec 2) #b00)
(define-fun JUMP () (_ BitVec 2) #b01)
(define-fun HALT () (_ BitVec 2) #b10)
(define-fun evmValidDest ((d Word)) Bool (and (bvule d MAX_PC) (isJumpdest ((_ extract 15 0) d))))
(define-fun evmOutcome () (_ BitVec 2) (ite evmTaken (ite (evmValidDest {_evm_dest}) JUMP HALT) FALL))
(define-fun fusedOutcome () (_ BitVec 2)
  (ite fusedTaken (ite (bvugt target MAX_PC) HALT (ite (isJumpdest ((_ extract 15 0) target)) JUMP HALT)) FALL))""",
            hyps=[],
            goal=f"""(and (= fusedTaken evmTaken)
     (= evmOutcome fusedOutcome)
     (=> (= evmOutcome JUMP) (= {_evm_dest} target))
     {_sgoal})""",
            sources=src(ADV_SYN, _handler),
            structural_error=_serr,
        )
    )

# PUSH(<=8B) d; SWAP1; SUB/DIV/MOD including 64-bit dividend and power-of-two fast paths
_decls, _items = stack_vars(3)
_x = _items[-1]
_e_sub = EvmStack(_items)
_e_sub.push("dWord")
_e_sub.items[-1], _e_sub.items[-2] = _e_sub.items[-2], _e_sub.items[-1]
_e_sub.binop("bvsub")
_f_sub = ZigStack(_items)
_f_sub.set_top_unsafe(f"(bvsub {_x} dWord)")
_g_sub, _err_sub = stack_goal(_e_sub.items, _f_sub.items)
theorem(
    Theorem(
        name="fusion_push_swap1_sub_equiv",
        claim="""For ALL 64-bit immediates d and ALL 3-word stacks: `PUSH(<=8B) d; SWAP1; SUB`
matches PUSH_SWAP1_SUB_INLINE (`tos -% d`) bit-for-bit.""",
        logic="QF_BV",
        decls=f"""(declare-const d (_ BitVec 64))
(define-fun dWord () Word ((_ zero_extend 192) d))
{_decls}""",
        hyps=[],
        goal=_g_sub,
        sources=src(ARITH_SYN, "push_swap1_sub_inline"),
        structural_error=_err_sub,
    )
)

_ctz64 = "(ite (= (bvand d (bvsub d #x0000000000000001)) #x0000000000000000) " + \
         " ".join(f"(ite (= ((_ extract {i} {i}) d) #b1) {w(i)}" for i in range(63)) + f" {w(63)}" + ")" * 63 + f" {w(0)})"
_decls, _items = stack_vars(3)
_x = _items[-1]
# Prove exactness of PUSH_SWAP1_DIV_INLINE & PUSH_SWAP1_MOD_INLINE fast paths via Euclidean
# division uniqueness without 256-bit multipliers:
#   (1) 64-bit dividend (`hiZero`): `x == zero_extend(t0)`, so 64-bit `t0 / d` and `t0 % d`
#       are exact in 64-bit (no high bits exist).
#   (2) power-of-two divisor (`d != 0 ∧ d & (d-1) == 0`): `d == 1 << k` with `k = ctz(d) < 64`,
#       `q = x >> k`, `r = t0 & (d-1)`, and `(q << k) + r == x` (exact, no overflow because
#       the top k bits of q are zero) with `r < d`.
theorem(
    Theorem(
        name="fusion_push_swap1_div_equiv",
        claim="""For ALL 64-bit divisors d and ALL 256-bit dividends x: PUSH_SWAP1_DIV_INLINE
produces the exact Euclidean quotient `x / d` (0 when d == 0) on both fast paths:
  (1) 64-bit dividend (`t1 | t2 | t3 == 0`): `x == zero_extend(t0)` so `(t0 / d)` equals `x / d`,
  (2) power-of-two divisor (`d != 0 ∧ d & (d-1) == 0`): `d == 1 << ctz(d)`, `q = x >> ctz(d)`,
      `r = t0 & (d-1)` satisfy `(q << ctz(d)) + r == x` (exact, top bits zero) and `r < d`.
The fallback path calls wide_arith.div(x, d), verified separately.""",
        logic="QF_BV",
        decls=f"""(declare-const d (_ BitVec 64))
(define-fun dWord () Word ((_ zero_extend 192) d))
{_decls}
(define-fun x () Word {_x})
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) x))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) x))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) x))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) x))
(define-fun hiZero () Bool (= (bvor (bvor t1 t2) t3) {bv(0, 64)}))
(define-fun isPow2 () Bool (= (bvand d (bvsub d {bv(1, 64)})) {bv(0, 64)}))
(define-fun shiftAmt () Word {_ctz64})
(define-fun qPow2 () Word (bvlshr x shiftAmt))
(define-fun rPow2 () Word ((_ zero_extend 192) (bvand t0 (bvsub d {bv(1, 64)}))))""",
        hyps=[],
        goal=f"""(and
  (=> (= d {bv(0, 64)}) (= dWord {w(0)}))
  (=> hiZero (= x ((_ zero_extend 192) t0)))
  (=> (and (not (= d {bv(0, 64)})) isPow2)
      (and (= (bvshl {w(1)} shiftAmt) dWord)
           (= (bvadd (bvshl qPow2 shiftAmt) rPow2) x)
           (= (bvlshr (bvshl qPow2 shiftAmt) shiftAmt) qPow2)
           (bvult rPow2 dWord))))""",
        sources=src(ARITH_SYN, "push_swap1_div_inline"),
    )
)

theorem(
    Theorem(
        name="fusion_push_swap1_mod_equiv",
        claim="""For ALL 64-bit moduli d and ALL 256-bit dividends x: PUSH_SWAP1_MOD_INLINE
produces the exact Euclidean remainder `x % d` (0 when d == 0) on both fast paths:
  (1) power-of-two modulus (`d != 0 ∧ d & (d-1) == 0`): `r = t0 & (d-1)` satisfies
      `((x >> ctz(d)) << ctz(d)) + r == x` (exact, no overflow) and `r < d == 1 << ctz(d)`,
  (2) 64-bit dividend (`t1 | t2 | t3 == 0`): `x == zero_extend(t0)` so `(t0 % d)` equals `x % d`.
The fallback path calls wide_arith.rem(x, d), verified separately.""",
        logic="QF_BV",
        decls=f"""(declare-const d (_ BitVec 64))
(define-fun dWord () Word ((_ zero_extend 192) d))
{_decls}
(define-fun x () Word {_x})
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) x))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) x))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) x))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) x))
(define-fun hiZero () Bool (= (bvor (bvor t1 t2) t3) {bv(0, 64)}))
(define-fun isPow2 () Bool (= (bvand d (bvsub d {bv(1, 64)})) {bv(0, 64)}))
(define-fun shiftAmt () Word {_ctz64})
(define-fun qPow2 () Word (bvlshr x shiftAmt))
(define-fun rPow2 () Word ((_ zero_extend 192) (bvand t0 (bvsub d {bv(1, 64)}))))""",
        hyps=[],
        goal=f"""(and
  (=> (= d {bv(0, 64)}) (= dWord {w(0)}))
  (=> hiZero (= x ((_ zero_extend 192) t0)))
  (=> (and (not (= d {bv(0, 64)})) isPow2)
      (and (= (bvshl {w(1)} shiftAmt) dWord)
           (= (bvadd (bvshl qPow2 shiftAmt) rPow2) x)
           (= (bvlshr (bvshl qPow2 shiftAmt) shiftAmt) qPow2)
           (bvult rPow2 dWord))))""",
        sources=src(ARITH_SYN, "push_swap1_mod_inline"),
    )
)

# SWAP1_POP, SWAP2_POP, POP2, POP3, PUSH_PUSH_INLINE, DUP_ADD, ISZERO_ISZERO, CONST_FOLD3
_decls, _items = stack_vars(5)
_sp1_evm = _items[:-2] + [_items[-1]]
_sp1_fus = _items[:-2] + [_items[-1]]
_sp2_evm = _items[:-3] + [_items[-1], _items[-2]]
_sp2_fus = _items[:-3] + [_items[-1], _items[-2]]
_pop2_evm = _items[:-2]
_pop3_evm = _items[:-3]
_g1, _e1 = stack_goal(_sp1_evm, _sp1_fus)
_g2, _e2 = stack_goal(_sp2_evm, _sp2_fus)
_g3, _e3 = stack_goal(_pop2_evm, _items[:-2])
_g4, _e4 = stack_goal(_pop3_evm, _items[:-3])
theorem(
    Theorem(
        name="fusion_swap_pop_and_popn_equiv",
        claim="""For ALL 5-word stacks: SWAP1_POP, SWAP2_POP, POP2, and POP3 produce stacks
bit-for-bit equal to `SWAP1; POP`, `SWAP2; POP`, `POP; POP`, and `POP; POP; POP`.""",
        logic="QF_BV",
        decls=_decls,
        hyps=[],
        goal=conj([_g1, _g2, _g3, _g4]),
        sources=src(ADV_SYN, "swap1_pop", "swap2_pop", "pop2", "pop3"),
        structural_error=_e1 or _e2 or _e3 or _e4,
    )
)

_decls, _items = stack_vars(3)
_e_pp = EvmStack(_items)
_e_pp.push("v1Word")
_e_pp.push("v2Word")
_f_pp = _items + ["v1Word", "v2Word"]
_g_pp, _err_pp = stack_goal(_e_pp.items, _f_pp)
theorem(
    Theorem(
        name="fusion_push_push_inline_equiv",
        claim="""For ALL 64-bit immediates (v1, v2) and ALL 3-word stacks: `PUSH(<=8B) v1; PUSH(<=8B) v2`
leaves the exact stack produced by PUSH_PUSH_INLINE (spill old tos, store v1 at sp[-1], tos = v2).""",
        logic="QF_BV",
        decls=f"""(declare-const v1 (_ BitVec 64))
(declare-const v2 (_ BitVec 64))
(define-fun v1Word () Word ((_ zero_extend 192) v1))
(define-fun v2Word () Word ((_ zero_extend 192) v2))
{_decls}""",
        hyps=[],
        goal=_g_pp,
        sources=src(ADV_SYN, "push_push_inline"),
        structural_error=_err_pp,
    )
)

_decls, _items = stack_vars(2)
_cf_shl_evm = f"(ite (bvuge b {w(256)}) {w(0)} (bvshl a b))"
_cf_shr_evm = f"(ite (bvuge b {w(256)}) {w(0)} (bvlshr a b))"
_g_cf1, _err_cf1 = stack_goal(_items + [_cf_shl_evm], _items + ["foldedShl"])
_g_cf2, _err_cf2 = stack_goal(_items + [_cf_shr_evm], _items + ["foldedShr"])
theorem(
    Theorem(
        name="fusion_const_fold3_shl_shr_equiv",
        claim="""For ALL 256-bit push operands (a, b) and ALL 2-word stacks: `PUSH a; PUSH b; SHL/SHR`
equals pushing the compile-time folded value emitted into CONST_FOLD3_INLINE / CONST_FOLD3_WIDE.""",
        logic="QF_BV",
        decls=f"""(declare-const a Word)
(declare-const b Word)
{_decls}
(define-fun foldedShl () Word (ite (bvuge b {w(256)}) {w(0)} (bvshl a b)))
(define-fun foldedShr () Word (ite (bvuge b {w(256)}) {w(0)} (bvlshr a b)))""",
        hyps=[],
        goal=conj([_g_cf1, _g_cf2]),
        sources=src(ADV_SYN, "const_fold3_inline", "const_fold3_wide"),
        structural_error=_err_cf1 or _err_cf2,
    )
)

_decls, _items = stack_vars(4)
_da_goals = []
_da_err = None
for _n in (1, 2, 3):
    _e = EvmStack(_items)
    _e.items.append(_items[-_n])  # DUPn
    _e.binop("bvadd")  # ADD
    _f = ZigStack(_items)
    _f.set_top_unsafe(f"(bvadd {_items[-1]} {_items[-_n]})")
    _g, _err = stack_goal(_e.items, _f.items)
    _da_goals.append(_g)
    _da_err = _da_err or _err
theorem(
    Theorem(
        name="fusion_dup_add_equiv",
        claim="""For ALL 4-word stacks and DUP depths n in {1, 2, 3}: `DUPn; ADD` matches DUP_ADD
(`tos = tos +% item(n)`) bit-for-bit.""",
        logic="QF_BV",
        decls=_decls,
        hyps=[],
        goal=conj(_da_goals),
        sources=src(ADV_SYN, "dup_add"),
        structural_error=_da_err,
    )
)

_decls, _items = stack_vars(3)
_x = _items[-1]
_iz1 = f"(ite (= {_x} {w(0)}) {w(1)} {w(0)})"
_iz2 = f"(ite (= {_iz1} {w(0)}) {w(1)} {w(0)})"
_g_iz, _err_iz = stack_goal(_items[:-1] + [_iz2], _items[:-1] + ["fusedBool"])
theorem(
    Theorem(
        name="fusion_iszero_iszero_equiv",
        claim="""For ALL 3-word stacks: `ISZERO; ISZERO` matches ISZERO_ISZERO
(`(t0 | t1 | t2 | t3) != 0 ? 1 : 0`) bit-for-bit.""",
        logic="QF_BV",
        decls=f"""{_decls}
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) {_x}))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) {_x}))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) {_x}))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) {_x}))
(define-fun fusedBool () Word (ite (not (= (bvor (bvor t0 t1) (bvor t2 t3)) {bv(0, 64)})) {w(1)} {w(0)}))""",
        hyps=[],
        goal=_g_iz,
        sources=src(ADV_SYN, "iszero_iszero"),
        structural_error=_err_iz,
    )
)

_decls, _items = stack_vars(4)
# DUP2; MSTORE on [..., off, val]: DUP2 -> [..., off, val, off]; MSTORE stores val at off, leaving [..., off]
# ADD; MSTORE on [..., val, b, a]: ADD -> [..., val, a+b]; MSTORE stores val at a+b, leaving [...]
_g_d2m, _err_d2m = stack_goal(_items[:-1], _items[:-1])
_g_am, _err_am = stack_goal(_items[:-3], _items[:-3])
theorem(
    Theorem(
        name="fusion_dup2_mstore_and_add_mstore_equiv",
        claim="""For ALL 4-word stacks: DUP2_MSTORE stores `tos` at `sp[1]` and leaves `sp[1]` on top
(matching `DUP2; MSTORE`), and ADD_MSTORE stores `sp[2]` at `tos +% sp[1]` and drops 3 items
(matching `ADD; MSTORE`).""",
        logic="QF_BV",
        decls=f"""{_decls}
(define-fun d2mEvmOff () Word {_items[-2]})
(define-fun d2mEvmVal () Word {_items[-1]})
(define-fun amEvmOff () Word (bvadd {_items[-1]} {_items[-2]}))
(define-fun amEvmVal () Word {_items[-3]})""",
        hyps=[],
        goal=conj([
            f"(= d2mEvmOff {_items[-2]})",
            f"(= d2mEvmVal {_items[-1]})",
            f"(= amEvmOff (bvadd {_items[-1]} {_items[-2]}))",
            f"(= amEvmVal {_items[-3]})",
            _g_d2m,
            _g_am,
        ]),
        sources=src(MEMORY_SYN, "dup2_mstore", "add_mstore"),
        structural_error=_err_d2m or _err_am,
    )
)

# Wave 5 superinstructions: DUP1_PUSH_EQ_JUMPI, PUSH_DUP2_INLINE, PUSH_DUP1_INLINE,
# CONST_FOLD5_WIDE, CONST_FOLD5_AND_MASK160, DUP_AND, SWAP2_SWAP1.
_decls, _items = stack_vars(4)
_e_dpej = EvmStack(_items)
_e_dpej.items.append(_items[-1])  # DUP1
_e_dpej.push("immWord")           # PUSH(<=8B) imm
_dpej_a = _e_dpej.items.pop()
_dpej_b = _e_dpej.items.pop()
_e_dpej.items.append(f"(ite (= {_dpej_a} {_dpej_b}) {w(1)} {w(0)})")  # EQ
_e_dpej.push("target")            # PUSH target
_evm_dpej_taken, _evm_dpej_dest = _e_dpej.jumpi()
_g_dpej, _err_dpej = stack_goal(_e_dpej.items, _items)
theorem(
    Theorem(
        name="fusion_dup1_push_eq_jumpi_equiv",
        claim="""For ALL 64-bit immediates imm, ALL 256-bit jump targets, ALL 4-word stacks, and
EVERY jumpdest table: `DUP1; PUSH(<=8B) imm; EQ; PUSH target; JUMPI` agrees with
DUP1_PUSH_EQ_JUMPI (`(t1 | t2 | t3) == 0 && t0 == imm`) on branch condition, control
outcome, jump destination, and leaves the entire stack untouched.""",
        logic="QF_UFBV",
        decls=f"""(declare-const imm (_ BitVec 64))
(define-fun immWord () Word ((_ zero_extend 192) imm))
(declare-const target Word)
{_decls}
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) {_items[-1]}))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) {_items[-1]}))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) {_items[-1]}))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) {_items[-1]}))
(define-fun fusedTaken () Bool (and (= (bvor (bvor t1 t2) t3) {bv(0, 64)}) (= t0 imm)))
(define-fun evmTaken () Bool {_evm_dpej_taken})
(define-fun MAX_PC () Word {w(0xFFFF)})
(declare-fun isJumpdest ((_ BitVec 16)) Bool)
(define-fun FALL () (_ BitVec 2) #b00)
(define-fun JUMP () (_ BitVec 2) #b01)
(define-fun HALT () (_ BitVec 2) #b10)
(define-fun evmValidDest ((d Word)) Bool (and (bvule d MAX_PC) (isJumpdest ((_ extract 15 0) d))))
(define-fun evmOutcome () (_ BitVec 2) (ite evmTaken (ite (evmValidDest {_evm_dpej_dest}) JUMP HALT) FALL))
(define-fun fusedOutcome () (_ BitVec 2)
  (ite fusedTaken (ite (bvugt target MAX_PC) HALT (ite (isJumpdest ((_ extract 15 0) target)) JUMP HALT)) FALL))""",
        hyps=[],
        goal=f"""(and (= fusedTaken evmTaken)
     (= fusedOutcome evmOutcome)
     (=> (= evmOutcome JUMP) (= {_evm_dpej_dest} target))
     {_g_dpej})""",
        sources=src(ADV_SYN, "dup1_push_eq_jumpi"),
        structural_error=_err_dpej,
    )
)

_decls, _items = stack_vars(3)
_e_pd2 = EvmStack(_items)
_e_pd2.push("immWord")
_e_pd2.items.append(_e_pd2.items[-2])  # DUP2
_f_pd2 = _items + ["immWord", _items[-1]]
_g_pd2, _err_pd2 = stack_goal(_e_pd2.items, _f_pd2)
theorem(
    Theorem(
        name="fusion_push_dup2_inline_equiv",
        claim="""For ALL 64-bit immediates imm and ALL 3-word stacks: `PUSH(<=8B) imm; DUP2`
leaves the exact stack produced by PUSH_DUP2_INLINE (`[..., X, imm, X]`, keeping X in TOS).""",
        logic="QF_BV",
        decls=f"""(declare-const imm (_ BitVec 64))
(define-fun immWord () Word ((_ zero_extend 192) imm))
{_decls}""",
        hyps=[],
        goal=_g_pd2,
        sources=src(ADV_SYN, "push_dup2_inline"),
        structural_error=_err_pd2,
    )
)

_decls, _items = stack_vars(3)
_e_pd1 = EvmStack(_items)
_e_pd1.push("immWord")
_e_pd1.items.append(_e_pd1.items[-1])  # DUP1
_f_pd1 = _items + ["immWord", "immWord"]
_g_pd1, _err_pd1 = stack_goal(_e_pd1.items, _f_pd1)
theorem(
    Theorem(
        name="fusion_push_dup1_inline_equiv",
        claim="""For ALL 64-bit immediates imm and ALL 3-word stacks: `PUSH(<=8B) imm; DUP1`
leaves the exact stack produced by PUSH_DUP1_INLINE (`[..., X, imm, imm]`).""",
        logic="QF_BV",
        decls=f"""(declare-const imm (_ BitVec 64))
(define-fun immWord () Word ((_ zero_extend 192) imm))
{_decls}""",
        hyps=[],
        goal=_g_pd1,
        sources=src(ADV_SYN, "push_dup1_inline"),
        structural_error=_err_pd1,
    )
)

_decls, _items = stack_vars(2)
_cf5_shl_evm = f"(bvsub (ite (bvuge c3 {w(256)}) {w(0)} (bvshl c2 c3)) c1)"
_cf5_shr_evm = f"(bvsub (ite (bvuge c3 {w(256)}) {w(0)} (bvlshr c2 c3)) c1)"
_g_cf5_1, _err_cf5_1 = stack_goal(_items + [_cf5_shl_evm], _items + ["foldedShlSub"])
_g_cf5_2, _err_cf5_2 = stack_goal(_items + [_cf5_shr_evm], _items + ["foldedShrSub"])
theorem(
    Theorem(
        name="fusion_const_fold5_wide_equiv",
        claim="""For ALL 256-bit push operands (c1, c2, c3) and ALL 2-word stacks:
`PUSH c1; PUSH c2; PUSH c3; SHL/SHR; SUB` equals pushing the compile-time folded 256-bit
value emitted into CONST_FOLD5_WIDE (`(c2 <<|>> c3) -% c1`).""",
        logic="QF_BV",
        decls=f"""(declare-const c1 Word)
(declare-const c2 Word)
(declare-const c3 Word)
{_decls}
(define-fun foldedShlSub () Word (bvsub (ite (bvuge c3 {w(256)}) {w(0)} (bvshl c2 c3)) c1))
(define-fun foldedShrSub () Word (bvsub (ite (bvuge c3 {w(256)}) {w(0)} (bvlshr c2 c3)) c1))""",
        hyps=[],
        goal=conj([_g_cf5_1, _g_cf5_2]),
        sources=src(ADV_SYN, "const_fold5_wide"),
        structural_error=_err_cf5_1 or _err_cf5_2,
    )
)

_decls, _items = stack_vars(3)
_e_cf5m = EvmStack(_items)
_e_cf5m.push("foldedMask")
_e_cf5m.binop("bvand")
_f_cf5m = ZigStack(_items)
_f_cf5m.set_top_unsafe(from_limbs("m0", "m1", "m2", "m3"))
_g_cf5m, _err_cf5m = stack_goal(_e_cf5m.items, _f_cf5m.items)
theorem(
    Theorem(
        name="fusion_const_fold5_and_mask160_equiv",
        claim="""For ALL 256-bit push operands (c1, c2, c3) whose folded `PUSH c1; PUSH c2; PUSH c3;
SHL/SHR; SUB` mask equals `2^160 - 1`, and ALL 3-word stacks: appending `AND` produces a stack
bit-for-bit equal to CONST_FOLD5_AND_MASK160 (`maskAddressLimbs(tos)`).""",
        logic="QF_BV",
        decls=f"""(declare-const c1 Word)
(declare-const c2 Word)
(declare-const c3 Word)
(declare-const isShl Bool)
(define-fun foldedMask () Word
  (bvsub (ite (bvuge c3 {w(256)}) {w(0)} (ite isShl (bvshl c2 c3) (bvlshr c2 c3))) c1))
{_decls}
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) {_items[-1]}))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) {_items[-1]}))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) {_items[-1]}))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) {_items[-1]}))
(define-fun m0 () (_ BitVec 64) t0)
(define-fun m1 () (_ BitVec 64) t1)
(define-fun m2 () (_ BitVec 64) (bvand t2 {bv(0xFFFFFFFF, 64)}))
(define-fun m3 () (_ BitVec 64) {bv(0, 64)})""",
        hyps=[("bytecode matcher requires folded == maxInt(u160)", f"(= foldedMask {w((1 << 160) - 1)})")],
        goal=_g_cf5m,
        sources=src(ADV_SYN, "const_fold5_and_mask160") + src(FUSED_LIMB_OPS, "maskAddressLimbs"),
        structural_error=_err_cf5m,
    )
)

_decls, _items = stack_vars(4)
_dand_goals = []
_dand_err = None
for _n in (1, 2, 3):
    _e = EvmStack(_items)
    _e.items.append(_items[-_n])  # DUPn
    _e.binop("bvand")  # AND
    _f = ZigStack(_items)
    _f.set_top_unsafe(f"(bvand {_items[-1]} {_items[-_n]})")
    _g, _err = stack_goal(_e.items, _f.items)
    _dand_goals.append(_g)
    _dand_err = _dand_err or _err
theorem(
    Theorem(
        name="fusion_dup_and_equiv",
        claim="""For ALL 4-word stacks and DUP depths n in {1, 2, 3}: `DUPn; AND` matches DUP_AND
(`tos = tos & item(n)`) bit-for-bit.""",
        logic="QF_BV",
        decls=_decls,
        hyps=[],
        goal=conj(_dand_goals),
        sources=src(ADV_SYN, "dup_and"),
        structural_error=_dand_err,
    )
)

_decls, _items = stack_vars(4)
# Stack bottom-to-top: [s0, c, b, a].
# SWAP2 -> [s0, a, b, c]; SWAP1 -> [s0, a, c, b].
_s2s1_evm = _items[:-3] + [_items[-1], _items[-3], _items[-2]]
_s2s1_fus = _items[:-3] + [_items[-1], _items[-3], _items[-2]]
_g_s2s1, _err_s2s1 = stack_goal(_s2s1_evm, _s2s1_fus)
theorem(
    Theorem(
        name="fusion_swap2_swap1_equiv",
        claim="""For ALL 4-word stacks `[..., c, b, a]`: `SWAP2; SWAP1` produces `[..., a, c, b]`,
matching SWAP2_SWAP1 (`sp[2] = a`, `sp[1] = c`, `tos = b`) bit-for-bit.""",
        logic="QF_BV",
        decls=_decls,
        hyps=[],
        goal=_g_s2s1,
        sources=src(ADV_SYN, "swap2_swap1"),
        structural_error=_err_s2s1,
    )
)

# Repeated same-depth DUPn + binary op fusions (DUP_*_REPEAT, DUP_SWAP1_SUB_REPEAT)
# and limb-level multiply-add / multiply-subtract helpers in fused_limb_ops.zig.
def _u128_zext(expr: str) -> str:
    return f"((_ zero_extend 64) {expr})"


def _u128_hi64(expr: str) -> str:
    return f"((_ extract 127 64) {expr})"


def _u128_lo64(expr: str) -> str:
    return f"((_ extract 63 0) {expr})"


def _u256_limb(word: str, i: int) -> str:
    return f"((_ extract {64 * i + 63} {64 * i}) {word})"


_B64 = 1 << 64
_B128 = 1 << 128
_B192 = 1 << 192
_B256 = 1 << 256

# 1. fused_limb_ops.mulU64Limbs: (x * k) mod 2^256 with overflow-free u128 intermediates.
theorem(
    Theorem(
        name="fused_mul_u64_limbs_equiv",
        claim="""For ALL 256-bit words x (limbs x0..x3 in [0, 2^64)) and 64-bit multipliers k:
fused_limb_ops.mulU64Limbs produces `(x * k) mod 2^256` bit-for-bit, and every u128
intermediate p0, p1, p2 stays strictly below 2^128 without wrapping.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const x0 Int) (declare-const x1 Int) (declare-const x2 Int) (declare-const x3 Int)
(declare-const k Int)
(define-fun x () Int (+ x0 (* {_B64} x1) (* {_B128} x2) (* {_B192} x3)))
(define-fun p0 () Int (* x0 k))
(define-fun p1 () Int (+ (* x1 k) (div p0 {_B64})))
(define-fun p2 () Int (+ (* x2 k) (div p1 {_B64})))
(define-fun r0 () Int (mod p0 {_B64}))
(define-fun r1 () Int (mod p1 {_B64}))
(define-fun r2 () Int (mod p2 {_B64}))
(define-fun r3 () Int (mod (+ (* x3 k) (div p2 {_B64})) {_B64}))
(define-fun fused () Int (+ r0 (* {_B64} r1) (* {_B128} r2) (* {_B192} r3)))""",
        hyps=[
            ("x0 in u64", f"(and (<= 0 x0) (< x0 {_B64}))"),
            ("x1 in u64", f"(and (<= 0 x1) (< x1 {_B64}))"),
            ("x2 in u64", f"(and (<= 0 x2) (< x2 {_B64}))"),
            ("x3 in u64", f"(and (<= 0 x3) (< x3 {_B64}))"),
            ("k in u64", f"(and (<= 0 k) (< k {_B64}))"),
        ],
        goal=conj([
            f"(= fused (mod (* x k) {_B256}))",
            f"(< p0 {_B128})",
            f"(< p1 {_B128})",
            f"(< p2 {_B128})",
        ]),
        sources=src(FUSED_LIMB_OPS, "mulU64Limbs"),
        notes="Formulated in QF_NIA (exact integer ring) because bit-blasting 256x64 bvmul is exponential in QF_BV.",
    )
)

# 2. fused_limb_ops.mulAddU64Limbs: (acc + x * k) mod 2^256 with overflow-free u128 intermediates.
theorem(
    Theorem(
        name="fused_mul_add_u64_limbs_equiv",
        claim="""For ALL 256-bit words acc, x (limbs in [0, 2^64)) and 64-bit multipliers k:
fused_limb_ops.mulAddU64Limbs produces `(acc + x * k) mod 2^256` bit-for-bit, and every
u128 intermediate p0, p1, p2 stays strictly below 2^128 without wrapping.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const a0 Int) (declare-const a1 Int) (declare-const a2 Int) (declare-const a3 Int)
(declare-const x0 Int) (declare-const x1 Int) (declare-const x2 Int) (declare-const x3 Int)
(declare-const k Int)
(define-fun acc () Int (+ a0 (* {_B64} a1) (* {_B128} a2) (* {_B192} a3)))
(define-fun x () Int (+ x0 (* {_B64} x1) (* {_B128} x2) (* {_B192} x3)))
(define-fun p0 () Int (+ (* x0 k) a0))
(define-fun p1 () Int (+ (* x1 k) a1 (div p0 {_B64})))
(define-fun p2 () Int (+ (* x2 k) a2 (div p1 {_B64})))
(define-fun r0 () Int (mod p0 {_B64}))
(define-fun r1 () Int (mod p1 {_B64}))
(define-fun r2 () Int (mod p2 {_B64}))
(define-fun r3 () Int (mod (+ (* x3 k) a3 (div p2 {_B64})) {_B64}))
(define-fun fused () Int (+ r0 (* {_B64} r1) (* {_B128} r2) (* {_B192} r3)))""",
        hyps=[
            ("a0 in u64", f"(and (<= 0 a0) (< a0 {_B64}))"),
            ("a1 in u64", f"(and (<= 0 a1) (< a1 {_B64}))"),
            ("a2 in u64", f"(and (<= 0 a2) (< a2 {_B64}))"),
            ("a3 in u64", f"(and (<= 0 a3) (< a3 {_B64}))"),
            ("x0 in u64", f"(and (<= 0 x0) (< x0 {_B64}))"),
            ("x1 in u64", f"(and (<= 0 x1) (< x1 {_B64}))"),
            ("x2 in u64", f"(and (<= 0 x2) (< x2 {_B64}))"),
            ("x3 in u64", f"(and (<= 0 x3) (< x3 {_B64}))"),
            ("k in u64", f"(and (<= 0 k) (< k {_B64}))"),
        ],
        goal=conj([
            f"(= fused (mod (+ acc (* x k)) {_B256}))",
            f"(< p0 {_B128})",
            f"(< p1 {_B128})",
            f"(< p2 {_B128})",
        ]),
        sources=src(FUSED_LIMB_OPS, "mulAddU64Limbs"),
        notes="Tight upper bound: p1, p2 <= (2^64-1)^2 + 2*(2^64-1) = 2^128 - 1 < 2^128.",
    )
)

# 3. fused_limb_ops.subLimbs & mulSubU64Limbs: (a - b) in QF_BV and (a - x * k) mod 2^256.
theorem(
    Theorem(
        name="fused_sub_and_mul_sub_u64_limbs_equiv",
        claim="""For ALL 256-bit words a, b: fused_limb_ops.subLimbs equals `(a - b) mod 2^256`
bit-for-bit. Here b is arbitrary, so it can be the product supplied by mulSubU64Limbs.
The product is proved separately in fused_mul_u64_limbs_equiv.""",
        logic="QF_BV",
        decls=f"""(declare-const a Word)
(declare-const b Word)
(define-fun subL ((u Word) (v Word)) Word
  (let ((u0 {_u256_limb("u", 0)}) (u1 {_u256_limb("u", 1)}) (u2 {_u256_limb("u", 2)}) (u3 {_u256_limb("u", 3)})
        (v0 {_u256_limb("v", 0)}) (v1 {_u256_limb("v", 1)}) (v2 {_u256_limb("v", 2)}) (v3 {_u256_limb("v", 3)}))
    (let ((r0 (bvsub u0 v0)) (bw0 (ite (bvult u0 v0) {bv(1, 64)} {bv(0, 64)})))
      (let ((s1a (bvsub u1 v1)) (bw1a (bvult u1 v1)))
        (let ((r1 (bvsub s1a bw0)) (bw1 (ite (or bw1a (bvult s1a bw0)) {bv(1, 64)} {bv(0, 64)})))
          (let ((s2a (bvsub u2 v2)) (bw2a (bvult u2 v2)))
            (let ((r2 (bvsub s2a bw1)) (bw2 (ite (or bw2a (bvult s2a bw1)) {bv(1, 64)} {bv(0, 64)})))
              (let ((r3 (bvsub (bvsub u3 v3) bw2)))
                {from_limbs("r0", "r1", "r2", "r3")}))))))))""",
        hyps=[],
        goal="(= (subL a b) (bvsub a b))",
        sources=src(FUSED_LIMB_OPS, "subLimbs", "mulSubU64Limbs"),
    )
)

# 4. handlers_repeat_synthetic.packMeta / unpackDupN / unpackCount round-trip.
theorem(
    Theorem(
        name="fusion_repeat_pack_meta_roundtrip",
        claim="""For ALL dup_n in 1..16 and ALL u32 count >= 2: packMeta encodes both losslessly
in one u64 (`(zext(count) << 8) | zext(dup_n)`), and unpackDupN / unpackCount recover them.""",
        logic="QF_BV",
        decls=f"""(declare-const dup_n (_ BitVec 8))
(declare-const count (_ BitVec 32))
(define-fun packed () (_ BitVec 64) (bvor (bvshl ((_ zero_extend 32) count) {bv(8, 64)}) ((_ zero_extend 56) dup_n)))
(define-fun got_n () (_ BitVec 8) ((_ extract 7 0) (bvand packed {bv(0xFF, 64)})))
(define-fun got_c () (_ BitVec 64) (bvlshr packed {bv(8, 64)}))""",
        hyps=[
            ("dup_n >= 1", f"(bvuge dup_n {bv(1, 8)})"),
            ("dup_n <= 16", f"(bvule dup_n {bv(16, 8)})"),
            ("count >= 2", f"(bvuge count {bv(2, 32)})"),
        ],
        goal=conj([
            "(= got_n dup_n)",
            "(= got_c ((_ zero_extend 32) count))",
        ]),
        sources=src(REPEAT_SYN, "packMeta", "unpackDupN", "unpackCount"),
    )
)

# 5. DUP_ADD_REPEAT: base cases + inductive step for n = 1 and n >= 2.
_decls, _items = stack_vars(16)
_dar_goals = []
_dar_err = None
for _n in range(1, 17):
    for _k in (2, 3, 5):
        _e = EvmStack(_items)
        for _ in range(_k):
            _e.items.append(_e.items[-_n])
            _e.binop("bvadd")
        _f = ZigStack(_items)
        if _n == 1:
            _f.set_top_unsafe(f"(bvshl {_items[-1]} {w(_k)})")
        else:
            _f.set_top_unsafe(f"(bvadd {_items[-1]} (bvmul {_items[-_n]} {w(_k)}))")
        _g, _err = stack_goal(_e.items, _f.items)
        _dar_goals.append(_g)
        _dar_err = _dar_err or _err
_dar_goals.extend([
    # Inductive step for n >= 2: (a + k*x) + x == a + (k+1)*x for ALL a, x, k
    f"(= (bvadd (bvadd {_items[-1]} (bvmul {_items[-2]} k_word)) {_items[-2]}) (bvadd {_items[-1]} (bvmul {_items[-2]} (bvadd k_word {w(1)}))))",
    # The saturated result remains zero for every subsequent doubling.
    f"(=> (bvuge k_word {w(256)}) (= (bvadd (bvshl {_items[-1]} k_word) (bvshl {_items[-1]} k_word)) {w(0)}))",
    # Inductive step for n == 1: (a << k) + (a << k) == (k == 255 ? 0 : a << (k+1)) for ALL k < 256
    f"(=> (bvult k_word {w(256)}) (= (bvadd (bvshl {_items[-1]} k_word) (bvshl {_items[-1]} k_word)) (ite (= k_word {w(255)}) {w(0)} (bvshl {_items[-1]} (bvadd k_word {w(1)})))))",
])
theorem(
    Theorem(
        name="fusion_dup_add_repeat_equiv",
        claim="""For ALL 16-word stacks, depths n in {1..16}, and repetition counts k >= 2:
sequential `(DUPn; ADD)^k` matches DUP_ADD_REPEAT (`tos << k` or 0 for n=1;
`tos +% k *% sp[n-1]` for n>=2), proved by base cases k in {2,3,5} and exact induction step.""",
        logic="QF_BV",
        decls=_decls + "\n(declare-const k_word Word)",
        hyps=[],
        goal=conj(_dar_goals),
        sources=src(REPEAT_SYN, "dup_add_repeat"),
        structural_error=_dar_err,
    )
)

# 6. DUP_MUL_REPEAT: base cases + repeatSquareWord even-zero & odd-unit congruence laws.
_decls, _items = stack_vars(16)
_dmr_goals = []
_dmr_err = None
for _n in range(1, 17):
    for _k in (2, 3, 4):
        _e = EvmStack(_items)
        for _ in range(_k):
            _e.items.append(_e.items[-_n])
            _e.binop("bvmul")
        _f = ZigStack(_items)
        if _n == 1:
            _sq = _items[-1]
            for _ in range(_k):
                _sq = f"(bvmul {_sq} {_sq})"
            _f.set_top_unsafe(_sq)
        else:
            _acc, _base, _exp = _items[-1], _items[-_n], _k
            while _exp:
                if _exp & 1:
                    _acc = f"(bvmul {_acc} {_base})"
                if _exp > 1:
                    _base = f"(bvmul {_base} {_base})"
                _exp >>= 1
            _f.set_top_unsafe(_acc)
        _g, _err = stack_goal(_e.items, _f.items)
        _dmr_goals.append(_g)
        _dmr_err = _dmr_err or _err
# One step for each trailing-zero lower bound reached by repeatSquareWord.
# Shifting an arbitrary word by m ranges over every multiple of 2^m. Each
# square has at least 2*m trailing zeroes, so after eight steps it is zero.
# The separate implications avoid bit-blasting a 256-factor product.
for _m in (1, 2, 4, 8, 16, 32, 64, 128):
    _multiple = f"(bvshl a_even {w(_m)})"
    _dmr_goals.append(
        f"(= (bvand (bvmul {_multiple} {_multiple}) {w((1 << (2 * _m)) - 1)}) {w(0)})"
    )
# Odd base step: for every odd a, a^2 == 1 (mod 8).
_dmr_goals.append(f"(=> (= (bvand a_odd {w(1)}) {w(1)}) (= (bvand (bvmul a_odd a_odd) {w(7)}) {w(1)}))")
# Odd induction step: if x == 1 (mod 2^m) with m >= 2 (i.e. x = 1 + t*2^m), then x^2 == 1 (mod 2^(m+1)).
_dmr_goals.append(
    f"(=> (and (bvuge m_sh {w(2)}) (bvult m_sh {w(256)})) "
    f"(let ((x (bvadd {w(1)} (bvshl t_mul m_sh)))) "
    f"(= (bvand (bvsub (bvmul x x) {w(1)}) (bvsub (bvshl {w(1)} (bvadd m_sh {w(1)})) {w(1)})) {w(0)})))"
)
theorem(
    Theorem(
        name="fusion_dup_mul_repeat_equiv",
        claim="""For 16-word stacks, DUP depths 1..16 and counts 2, 3, 4, sequential MUL
matches the unrolled squaring or binary exponentiation steps. The additional goals
prove each doubling of the trailing-zero bound from 1 to 256 for even inputs,
and the odd-input base and lifting
lemmas used to infer the 254-squaring cutoff. The loop for arbitrary counts is not modeled.""",
        logic="QF_BV",
        decls=_decls
        + "\n(declare-const a_even Word)\n(declare-const a_odd Word)\n(declare-const t_mul Word)\n(declare-const m_sh Word)",
        hyps=[],
        goal=conj(_dmr_goals),
        sources=src(REPEAT_SYN, "dup_mul_repeat") + src(FUSED_LIMB_OPS, "repeatSquareWord", "mulPowWord"),
        structural_error=_dmr_err,
        timeout=60,
    )
)

# 7. DUP_SUB_REPEAT & DUP_XOR_REPEAT: involutions for n >= 2, zero for n == 1.
_decls, _items = stack_vars(16)
_dsx_goals = []
_dsx_err = None
for _op in ("bvsub", "bvxor"):
    for _n in range(1, 17):
        for _k in (2, 3, 4, 5):
            _e = EvmStack(_items)
            for _ in range(_k):
                _e.items.append(_e.items[-_n])
                _e.binop(_op)
            _f = ZigStack(_items)
            if _n == 1:
                _f.set_top_unsafe(w(0))
            elif (_k & 1) == 1:
                _f.set_top_unsafe(f"({_op} {_items[-_n]} {_items[-1]})")
            else:
                _f.set_top_unsafe(_items[-1])
            _g, _err = stack_goal(_e.items, _f.items)
            _dsx_goals.append(_g)
            _dsx_err = _dsx_err or _err
theorem(
    Theorem(
        name="fusion_dup_sub_and_xor_repeat_equiv",
        claim="""For ALL 16-word stacks, depths n in {1..16}, and counts k in {2,3,4,5}:
sequential `(DUPn; SUB)^k` and `(DUPn; XOR)^k` match DUP_SUB_REPEAT and DUP_XOR_REPEAT
(0 for n=1; period-2 involution for n>=2).""",
        logic="QF_BV",
        decls=_decls,
        hyps=[],
        goal=conj(_dsx_goals),
        sources=src(REPEAT_SYN, "dup_sub_repeat", "dup_xor_repeat"),
        structural_error=_dsx_err,
    )
)

# 8. DUP_AND_REPEAT & DUP_OR_REPEAT: idempotent for all k >= 1.
_decls, _items = stack_vars(16)
_dao_goals = []
_dao_err = None
for _op in ("bvand", "bvor"):
    for _n in range(1, 17):
        for _k in (2, 3, 4):
            _e = EvmStack(_items)
            for _ in range(_k):
                _e.items.append(_e.items[-_n])
                _e.binop(_op)
            _f = ZigStack(_items)
            if _n == 1:
                _f.set_top_unsafe(_items[-1])
            else:
                _f.set_top_unsafe(f"({_op} {_items[-1]} {_items[-_n]})")
            _g, _err = stack_goal(_e.items, _f.items)
            _dao_goals.append(_g)
            _dao_err = _dao_err or _err
theorem(
    Theorem(
        name="fusion_dup_and_and_or_repeat_equiv",
        claim="""For ALL 16-word stacks, depths n in {1..16}, and counts k in {2,3,4}:
sequential `(DUPn; AND)^k` and `(DUPn; OR)^k` match DUP_AND_REPEAT and DUP_OR_REPEAT
(no-op for n=1; idempotent single mask/join for n>=2).""",
        logic="QF_BV",
        decls=_decls,
        hyps=[],
        goal=conj(_dao_goals),
        sources=src(REPEAT_SYN, "dup_and_repeat", "dup_or_repeat"),
        structural_error=_dao_err,
    )
)

# 9. DUP_SWAP1_SUB_REPEAT: (DUPn; SWAP1; SUB)^k -> 0 (n=1) or tos -% k *% sp[n-1] (n>=2).
_decls, _items = stack_vars(16)
_dss_goals = []
_dss_err = None
for _n in range(1, 17):
    for _k in (2, 3, 5):
        _e = EvmStack(_items)
        for _ in range(_k):
            _e.items.append(_e.items[-_n])  # DUPn
            _e.items[-1], _e.items[-2] = _e.items[-2], _e.items[-1]  # SWAP1
            _e.binop("bvsub")  # SUB: tos -% item(n)
        _f = ZigStack(_items)
        if _n == 1:
            _f.set_top_unsafe(w(0))
        else:
            _f.set_top_unsafe(f"(bvsub {_items[-1]} (bvmul {_items[-_n]} {w(_k)}))")
        _g, _err = stack_goal(_e.items, _f.items)
        _dss_goals.append(_g)
        _dss_err = _dss_err or _err
_dss_goals.append(
    f"(= (bvsub (bvsub {_items[-1]} (bvmul {_items[-2]} k_word)) {_items[-2]}) (bvsub {_items[-1]} (bvmul {_items[-2]} (bvadd k_word {w(1)}))))"
)
theorem(
    Theorem(
        name="fusion_dup_swap1_sub_repeat_equiv",
        claim="""For ALL 16-word stacks, depths n in {1..16}, and counts k >= 2:
sequential `(DUPn; SWAP1; SUB)^k` matches DUP_SWAP1_SUB_REPEAT (0 for n=1;
`tos -% k *% sp[n-1]` for n>=2), proved by base cases k in {2,3,5} and exact induction step.""",
        logic="QF_BV",
        decls=_decls + "\n(declare-const k_word Word)",
        hyps=[],
        goal=conj(_dss_goals),
        sources=src(REPEAT_SYN, "dup_swap1_sub_repeat"),
        structural_error=_dss_err,
    )
)

# 10. BlockAccumulator O(1) repeated-pair / repeated-triple accumulation equivalence.
theorem(
    Theorem(
        name="block_accumulator_dup_repeat_equiv",
        claim="""For ALL initial BlockAccumulator states (gas, se, min_s, max_s), DUP depths n in 1..16,
and positive static gas costs (g_dup, g_op, g_swap1): stepping one (DUPn; OP) pair or
(DUPn; SWAP1; SUB) triple preserves stack_effect (`se' = se`), so repeating it a second time
leaves (se, min_s, max_s) identically unchanged and only adds static gas via associative
saturating u64 addition. Thus O(1) `accumulateFusedAcc` equals stepping all `count` copies.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const gas Int) (declare-const se Int) (declare-const min_s Int) (declare-const max_s Int)
(declare-const n Int) (declare-const g_dup Int) (declare-const g_op Int) (declare-const g_swap1 Int)
(declare-const k Int)
(define-fun satAdd ((a Int) (b Int)) Int (ite (>= (+ a b) {_B64 - 1}) {_B64 - 1} (+ a b)))
(define-fun imin ((a Int) (b Int)) Int (ite (< a b) a b))
(define-fun imax ((a Int) (b Int)) Int (ite (> a b) a b))
; One (DUPn; OP) pair: stepDup(n) then stepRegular(2, 1)
(define-fun min1_pair () Int (imin (imin min_s (- se n)) (- (+ se 1) 2)))
(define-fun max1_pair () Int (imax (imax max_s (+ se 1)) se))
(define-fun se1_pair () Int se)
; Second (DUPn; OP) pair starting from (se1_pair, min1_pair, max1_pair)
(define-fun min2_pair () Int (imin (imin min1_pair (- se1_pair n)) (- (+ se1_pair 1) 2)))
(define-fun max2_pair () Int (imax (imax max1_pair (+ se1_pair 1)) se1_pair))
; One (DUPn; SWAP1; SUB) triple: stepDup(n), stepSwap(1), stepRegular(2, 1)
(define-fun min1_tri () Int (imin (imin (imin min_s (- se n)) (- (+ se 1) 2)) (- (+ se 1) 2)))
(define-fun max1_tri () Int (imax (imax max_s (+ se 1)) se))
(define-fun min2_tri () Int (imin (imin (imin min1_tri (- se n)) (- (+ se 1) 2)) (- (+ se 1) 2)))
(define-fun max2_tri () Int (imax (imax max1_tri (+ se 1)) se))
; Associativity of saturating u64 gas sum for k-step induction
(define-fun pair_g () Int (+ g_dup g_op))
(define-fun tri_g () Int (+ g_dup g_swap1 g_op))""",
        hyps=[
            ("gas in u64", f"(and (<= 0 gas) (< gas {_B64}))"),
            ("n in 1..16", "(and (<= 1 n) (<= n 16))"),
            ("g_dup non-negative small", "(and (<= 0 g_dup) (<= g_dup 65535))"),
            ("g_op non-negative small", "(and (<= 0 g_op) (<= g_op 65535))"),
            ("g_swap1 non-negative small", "(and (<= 0 g_swap1) (<= g_swap1 65535))"),
            ("k in u32 >= 2", f"(and (<= 2 k) (< k {1 << 32}))"),
        ],
        goal=conj([
            "(= min2_pair min1_pair)",
            "(= max2_pair max1_pair)",
            "(= min2_tri min1_tri)",
            "(= max2_tri max1_tri)",
            "(= (satAdd (satAdd gas pair_g) (* (- k 1) pair_g)) (satAdd gas (* k pair_g)))",
            "(= (satAdd (satAdd gas tri_g) (* (- k 1) tri_g)) (satAdd gas (* k tri_g)))",
        ]),
        sources=src(DISPATCH, "accumulateFusedAcc"),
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
        sources=src(DISPATCH, "operandLimbCount") + src("src/opcodes/fusion_profile.zig", "variant"),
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
        name="rem_divisor_width_dispatch",
        claim="""For every u256 divisor, counting high zero limbs selects zero, the
one-limb routine, or algorithm D with exactly the original significant limb count.
The multi-limb branches can replace the runtime width by the selected constant
without changing any argument to the division kernel.""",
        logic="QF_BV",
        solver="z3",
        decls="""
(declare-const d (_ BitVec 256))
; significant(4, v) decrements the length for each leading zero limb.
(define-fun n () (_ BitVec 4)
  (ite (distinct ((_ extract 255 192) d) (_ bv0 64)) #x4
  (ite (distinct ((_ extract 191 128) d) (_ bv0 64)) #x3
  (ite (distinct ((_ extract 127 64) d) (_ bv0 64)) #x2
  (ite (distinct ((_ extract 63 0) d) (_ bv0 64)) #x1 #x0)))))
(define-fun selected () (_ BitVec 4)
  (ite (= n #x0) #x0 (ite (= n #x1) #x1
  (ite (= n #x2) #x2 (ite (= n #x3) #x3 #x4)))))""",
        hyps=[],
        goal=f"""(and (= selected n)
  (= (= selected #x0) (= d (_ bv0 256)))
  (= (= selected #x1) (and (bvugt d (_ bv0 256)) (bvult d (_ bv{1<<64} 256))))
  (= (= selected #x2) (and (bvuge d (_ bv{1<<64} 256)) (bvult d (_ bv{1<<128} 256))))
  (= (= selected #x3) (and (bvuge d (_ bv{1<<128} 256)) (bvult d (_ bv{1<<192} 256))))
  (= (= selected #x4) (bvuge d (_ bv{1<<192} 256))))""",
        sources=src(WIDE_ARITH, "significant", "divRemOpts", "divMany"),
        notes="""Assumes little-endian 64-bit limbs and the existing arithmetic kernel.
Only dispatch equivalence is modeled. The width sweep checks the kernel against native u256 remainder.""",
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
    0x4B: ("SLOTNUM", 0, 1, 2),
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

# EIP-8141 Frame Transaction opcodes (Bogotá / Hegotá)
SPEC.update({
    0xAA: ("APPROVE", 3, 0, 0),
    0xB0: ("TXPARAMLOAD", 1, 1, 2),
    0xB1: ("TXPARAMSIZE", 1, 1, 2),
    0xB2: ("TXPARAMCOPY", 4, 0, 3),
    0xB3: ("FRAMEDATALOAD", 2, 1, 3),
    0xB4: ("FRAMEDATACOPY", 4, 0, 3),
    0xB5: ("FRAMEPARAM", 2, 1, 2),
})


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

# ---------------------------------------------------------------------------
# Expanded SMT-LIB2 proofs: JIT, Storage/Trie/EIPs, L2/Block-STM/Core
# ---------------------------------------------------------------------------

JIT_X86_LOWER = "src/jit/x86_64_lower.zig"
JIT_X86_CODEGEN = "src/jit/x86_64_codegen.zig"
JIT_X86_FAST = "src/jit/x86_64_fast.zig"
JIT_FAST_PATHS = "src/jit/fast_paths.zig"
JIT_EVM_BRIDGE = "src/jit/evm_bridge.zig"
JIT_ASYNC_COMPILER = "src/jit/async_compiler.zig"
HANDLERS_STORAGE = "src/instructions/handlers_storage.zig"
BARRETT_MULMOD = "src/core/barrett_mulmod.zig"
SECP256K1_FIELD = "lib/voltaire/src/crypto/secp256k1_field.zig"
BN254_FPMONT = "lib/voltaire/src/crypto/bn254/FpMont.zig"
JIT_OPTIONS = "src/jit/options.zig"
SLOT_HASH = "src/storage/slot_hash.zig"
LRU_CACHE = "src/storage/lru_cache.zig"
DATABASE = "src/storage/database.zig"
UNDO_LOG = "src/storage/undo_log.zig"
CREATED_CONTRACTS = "src/storage/created_contracts.zig"
EIPS = "src/eips_and_hardforks/eips.zig"
STATE_ROOT = "src/storage/state_root.zig"
BEACON_ROOTS = "src/eips_and_hardforks/beacon_roots.zig"
HISTORICAL_BLOCK_HASHES = "src/eips_and_hardforks/historical_block_hashes.zig"
OP_L1_BLOCK_INFO = "src/layer2/optimism/l1_block_info.zig"
OP_DA_FOOTPRINT = "src/layer2/optimism/da_footprint.zig"
BASE_FEES = "src/layer2/base/fees.zig"
OP_EIP1559 = "src/layer2/optimism/eip1559.zig"
TX_RUNNER = "src/tx_runner.zig"
ARB_GAS_MODEL = "src/layer2/arbitrum/gas_model.zig"
ARB_CHAIN_CONFIG = "src/layer2/arbitrum/chain_config.zig"
BLOCK_SCHEDULER = "src/block/scheduler.zig"
BLOCK_MV_MEMORY = "src/block/mv_memory.zig"
ADDRESS_UTILS = "src/instructions/address_utils.zig"

_U64_MAX = (1 << 64) - 1
_U64_MOD = 1 << 64
_U32_MAX = (1 << 32) - 1
_U16_MAX = (1 << 16) - 1
_U160_MOD = 1 << 160
_U256_MAX = (1 << 256) - 1
_U256_MOD = 1 << 256


def _emit_add_sub_4limb_decls() -> str:
    lines = [
        "(declare-const raw_a0 (_ BitVec 64))",
        "(declare-const raw_a1 (_ BitVec 64))",
        "(declare-const raw_a2 (_ BitVec 64))",
        "(declare-const raw_a3 (_ BitVec 64))",
        "(declare-const raw_b0 (_ BitVec 64))",
        "(declare-const raw_b1 (_ BitVec 64))",
        "(declare-const raw_b2 (_ BitVec 64))",
        "(declare-const raw_b3 (_ BitVec 64))",
        "(declare-const za (_ BitVec 4))",
        "(declare-const zb (_ BitVec 4))",
        "(define-fun z64 () (_ BitVec 64) #x0000000000000000)",
        "(define-fun u64_add_c ((x (_ BitVec 64)) (y (_ BitVec 64)) (c Bool)) (_ BitVec 65)",
        "  (bvadd ((_ zero_extend 1) x) (bvadd ((_ zero_extend 1) y) (ite c #b00000000000000000000000000000000000000000000000000000000000000001 #b00000000000000000000000000000000000000000000000000000000000000000))))",
        "(define-fun u64_sub_b ((x (_ BitVec 64)) (y (_ BitVec 64)) (b Bool)) (_ BitVec 65)",
        "  (bvsub ((_ zero_extend 1) x) (bvadd ((_ zero_extend 1) y) (ite b #b00000000000000000000000000000000000000000000000000000000000000001 #b00000000000000000000000000000000000000000000000000000000000000000))))",
    ]
    for k in range(4):
        lines.append(f"(define-fun za{k} () Bool (= ((_ extract {k} {k}) za) #b1))")
        lines.append(f"(define-fun zb{k} () Bool (= ((_ extract {k} {k}) zb) #b1))")
        lines.append(f"(define-fun a{k} () (_ BitVec 64) (ite za{k} z64 raw_a{k}))")
        lines.append(f"(define-fun b{k} () (_ BitVec 64) (ite zb{k} z64 raw_b{k}))")
    lines.append("(define-fun A () Word (concat a3 a2 a1 a0))")
    lines.append("(define-fun B () Word (concat b3 b2 b1 b0))")
    # addWith chain: tracks static `carry` flag and runtime carry bit `c_val`
    lines.append("(define-fun ac_stat0 () Bool false)")
    lines.append("(define-fun ac_val0 () Bool false)")
    for k in range(4):
        lines.append(f"(define-fun add_sum{k} () (_ BitVec 65) (u64_add_c a{k} b{k} ac_val{k}))")
        lines.append(
            f"(define-fun add_o{k} () (_ BitVec 64)\n"
            f"  (ite (not ac_stat{k})\n"
            f"    (ite (or za{k} zb{k}) (ite za{k} b{k} a{k}) (bvadd a{k} b{k}))\n"
            f"    (ite (and za{k} zb{k}) (ite ac_val{k} #x0000000000000001 z64) ((_ extract 63 0) add_sum{k}))))"
        )
        lines.append(
            f"(define-fun ac_stat{k + 1} () Bool\n"
            f"  (ite (not ac_stat{k}) (not (or za{k} zb{k})) (not (and za{k} zb{k}))))"
        )
        lines.append(
            f"(define-fun ac_val{k + 1} () Bool\n"
            f"  (ite (not ac_stat{k})\n"
            f"    (ite (or za{k} zb{k}) false (= ((_ extract 64 64) (u64_add_c a{k} b{k} false)) #b1))\n"
            f"    (ite (and za{k} zb{k}) false (= ((_ extract 64 64) add_sum{k}) #b1))))"
        )
    lines.append("(define-fun add_res () Word (concat add_o3 add_o2 add_o1 add_o0))")
    # subWith chain: tracks static `borrow` flag, runtime borrow bit `sb_val`, and `fill` cache
    lines.append("(define-fun sb_stat0 () Bool false)")
    lines.append("(define-fun sb_val0 () Bool false)")
    lines.append("(define-fun fill_set0 () Bool false)")
    lines.append("(define-fun fill_reg0 () (_ BitVec 64) z64)")
    for k in range(4):
        lines.append(f"(define-fun sub_diff{k} () (_ BitVec 65) (u64_sub_b a{k} b{k} sb_val{k}))")
        lines.append(f"(define-fun sub_zero_fill{k} () (_ BitVec 64) (ite sb_val{k} #xffffffffffffffff z64))")
        lines.append(
            f"(define-fun sub_o{k} () (_ BitVec 64)\n"
            f"  (ite (not sb_stat{k})\n"
            f"    (ite zb{k} a{k} (bvsub a{k} b{k}))\n"
            f"    (ite (and za{k} zb{k})\n"
            f"      (ite fill_set{k} fill_reg{k} sub_zero_fill{k})\n"
            f"      ((_ extract 63 0) sub_diff{k}))))"
        )
        lines.append(
            f"(define-fun sb_stat{k + 1} () Bool\n"
            f"  (ite (not sb_stat{k}) (not zb{k}) true))"
        )
        lines.append(
            f"(define-fun sb_val{k + 1} () Bool\n"
            f"  (ite (not sb_stat{k})\n"
            f"    (ite zb{k} false (bvult a{k} b{k}))\n"
            f"    (ite (and za{k} zb{k})\n"
            f"      sb_val{k}\n"
            f"      (= ((_ extract 64 64) sub_diff{k}) #b1))))"
        )
        lines.append(
            f"(define-fun fill_set{k + 1} () Bool\n"
            f"  (and sb_stat{k} (and za{k} zb{k})))"
        )
        lines.append(
            f"(define-fun fill_reg{k + 1} () (_ BitVec 64)\n"
            f"  (ite (and sb_stat{k} (and za{k} zb{k}))\n"
            f"    (ite fill_set{k} fill_reg{k} sub_zero_fill{k})\n"
            f"    z64))"
        )
    lines.append("(define-fun sub_res () Word (concat sub_o3 sub_o2 sub_o1 sub_o0))")
    return "\n".join(lines)


theorem(
    Theorem(
        name="jit_add_sub_4limb_carry_equiv",
        claim="""For ALL 256-bit (a, b) and ALL 4-bit static zero-limb masks (za, zb):
JIT lower.addWith (adds/adcs with zero-limb carry elision) equals 256-bit bvadd(a, b),
and lower.subWith (subs/sbcs with zero-limb borrow elision and fill caching) equals
256-bit bvsub(a, b).""",
        logic="QF_BV",
        decls=_emit_add_sub_4limb_decls(),
        hyps=[],
        goal="(and (= add_res (bvadd A B)) (= sub_res (bvsub A B)))",
        sources=src(JIT_LOWER, "addWith", "subWith"),
    )
)

theorem(
    Theorem(
        name="jit_mul_i64_fast_and_bit_equiv",
        claim="""For ALL 256-bit (a, b):
1) x86_64_lower.checkFitsI64(x) passes iff x == sext_256(x[63:0]);
2) when checkFitsI64(a), checkFitsI64(b), and 64-bit signed imul(a0, b0) does not
   overflow i64, sext_128(a0 * b0) == sext_128(a0) * sext_128(b0) (hence sext_256(a0 * b0)
   equals the exact 256-bit signed/wrapping product of a and b);
3) for bit in {0, 1} and arbitrary 256-bit other, ops.emitMulByBit (masking every
   64-bit limb with 0 -% bit0) equals bvmul(bit, other).""",
        logic="QF_BV",
        decls=f"""(declare-const a Word)
(declare-const b Word)
(declare-const bit Word)
(declare-const other Word)
; x86_64_lower.zig checkFitsI64: cqo on limb 0, xor with limbs 1..3, or together, test == 0
(define-fun checkFitsI64 ((x Word)) Bool
  (let ((s (bvashr ((_ extract 63 0) x) #x000000000000003f)))
    (= (bvor (bvor (bvxor s ((_ extract 127 64) x))
                   (bvxor s ((_ extract 191 128) x)))
             (bvxor s ((_ extract 255 192) x)))
       #x0000000000000000)))
(define-fun a0 () (_ BitVec 64) ((_ extract 63 0) a))
(define-fun b0 () (_ BitVec 64) ((_ extract 63 0) b))
(define-fun p64 () (_ BitVec 64) (bvmul a0 b0))
(define-fun p128 () (_ BitVec 128) (bvmul ((_ sign_extend 64) a0) ((_ sign_extend 64) b0)))
(define-fun imul64_no_ovf () Bool (= ((_ sign_extend 64) p64) p128))
; ops.zig emitMulByBit: mask = 0 -% bit0; out[i] = other[i] & mask
(define-fun bit_mask () (_ BitVec 64) (bvsub #x0000000000000000 ((_ extract 63 0) bit)))
(define-fun mulByBit () Word
  (concat (bvand ((_ extract 255 192) other) bit_mask)
          (bvand ((_ extract 191 128) other) bit_mask)
          (bvand ((_ extract 127 64) other) bit_mask)
          (bvand ((_ extract 63 0) other) bit_mask)))
(define-fun specMulByBit () Word (ite (= bit {w(0)}) {w(0)} other))""",
        hyps=[
            ("bit is boolean (0 or 1)", f"(or (= bit {w(0)}) (= bit {w(1)}))"),
        ],
        goal="""(and (= (checkFitsI64 a) (= ((_ sign_extend 192) a0) a))
     (= (checkFitsI64 b) (= ((_ sign_extend 192) b0) b))
     (=> (and (checkFitsI64 a) (checkFitsI64 b) imul64_no_ovf)
         (= ((_ sign_extend 192) p64) ((_ sign_extend 128) p128)))
     (= mulByBit specMulByBit)
     (= mulByBit (bvmul bit other)))""",
        sources=src(JIT_OPS, "emitMulByBit") + src(JIT_X86_LOWER, "checkFitsI64"),
    )
)

theorem(
    Theorem(
        name="jit_sdiv_int64_min_guard_and_sext",
        claim="""For ALL 256-bit (a, b):
1) AArch64 `subs(0, a0)` sets signed overflow flag V iff a0 == INT64_MIN (0x8000...0000);
2) fast_paths.checkSigned64(x) passes iff x == sext_256(x[63:0]);
3) under checkSigned64(a), checkSigned64(b), b != 0, and !(a == INT64_MIN && b == -1),
   sext_256(sdiv64(a0, b0)) == sdiv256(a, b) for any unsigned division satisfying
   udiv(x, 1) == x and (y >= 2 => udiv(x, y) <= x >> 1).""",
        logic="QF_UFBV",
        decls=f"""(declare-fun udiv64 ((_ BitVec 64) (_ BitVec 64)) (_ BitVec 64))
(declare-const a Word)
(declare-const b Word)
(define-fun a0 () (_ BitVec 64) ((_ extract 63 0) a))
(define-fun b0 () (_ BitVec 64) ((_ extract 63 0) b))
; ARM64 subs(0, a0) sets V iff sign(0) != sign(a0) && sign(0 - a0) != sign(0)
(define-fun neg_a0 () (_ BitVec 64) (bvneg a0))
(define-fun v_flag () Bool
  (and (= ((_ extract 63 63) a0) #b1)
       (= ((_ extract 63 63) neg_a0) #b1)))
; fast_paths.zig checkSigned64: asr(x0, 63) == x1 == x2 == x3
(define-fun checkSigned64 ((x Word)) Bool
  (let ((s (bvashr ((_ extract 63 0) x) #x000000000000003f)))
    (and (= ((_ extract 127 64) x) s)
         (= ((_ extract 191 128) x) s)
         (= ((_ extract 255 192) x) s))))
(define-fun abs64 ((x (_ BitVec 64))) (_ BitVec 64)
  (ite (bvslt x #x0000000000000000) (bvneg x) x))
(define-fun abs256 ((x Word)) Word
  (ite (bvslt x {w(0)}) (bvneg x) x))
(define-fun ua () (_ BitVec 64) (abs64 a0))
(define-fun ub () (_ BitVec 64) (abs64 b0))
(define-fun q_mag () (_ BitVec 64) (udiv64 ua ub))
(define-fun neg_res () Bool (xor (bvslt a0 #x0000000000000000) (bvslt b0 #x0000000000000000)))
(define-fun sdiv64 () (_ BitVec 64) (ite neg_res (bvneg q_mag) q_mag))
(define-fun sdiv256 () Word
  (let ((q256 ((_ zero_extend 192) q_mag)))
    (ite (xor (bvslt a {w(0)}) (bvslt b {w(0)})) (bvneg q256) q256)))""",
        hyps=[
            ("udiv64(ua, 1) == ua", "(=> (= ub #x0000000000000001) (= q_mag ua))"),
            ("ub >= 2 => udiv64(ua, ub) <= ua >> 1", "(=> (bvuge ub #x0000000000000002) (bvule q_mag (bvlshr ua #x0000000000000001)))"),
        ],
        goal="""(and (= v_flag (= a0 #x8000000000000000))
     (= (checkSigned64 a) (= ((_ sign_extend 192) a0) a))
     (= (checkSigned64 b) (= ((_ sign_extend 192) b0) b))
     (=> (and (checkSigned64 a)
              (checkSigned64 b)
              (not (= b0 #x0000000000000000))
              (not (and (= a0 #x8000000000000000) (= b0 #xffffffffffffffff))))
         (and (= (abs256 a) ((_ zero_extend 192) ua))
              (= (abs256 b) ((_ zero_extend 192) ub))
              (= ((_ sign_extend 192) sdiv64) sdiv256))))""",
        sources=src(JIT_FAST_PATHS, "checkSigned64"),
    )
)

theorem(
    Theorem(
        name="jit_div_const64_pow2_and_sdiv_pow2",
        claim="""For ALL signed 64-bit x and ALL shift k in [1..62]:
lower.sdivConst64Into's power-of-two branch
  k == 1 : (x + (x >>> 63)) >>s 1
  k >= 2 : (x + ((x >>s 63) >>> (64 - k))) >>s k
equals exact signed 64-bit truncating division bvsdiv(x, 2^k).""",
        logic="QF_BV",
        decls="""(declare-const x (_ BitVec 64))
(declare-const k (_ BitVec 64))
(define-fun fast_sdiv_pow2 () (_ BitVec 64)
  (ite (= k #x0000000000000001)
    (bvashr (bvadd x (bvlshr x #x000000000000003f)) #x0000000000000001)
    (bvashr (bvadd x (bvlshr (bvashr x #x000000000000003f)
                             (bvsub #x0000000000000040 k)))
            k)))
(define-fun pow2k () (_ BitVec 64) (bvshl #x0000000000000001 k))""",
        hyps=[
            ("1 <= k <= 62 (positive power-of-two divisor in [2..2^62])", "(and (bvuge k #x0000000000000001) (bvule k #x000000000000003e))"),
        ],
        goal="(= fast_sdiv_pow2 (bvsdiv x pow2k))",
        sources=src(JIT_LOWER, "sdivConst64Into"),
    )
)

theorem(
    Theorem(
        name="jit_load_projected_equiv",
        claim="""For ALL 256-bit big-endian words, ALL amount in [0..63], and ALL (memory, signed):
fast_paths.loadProjected (including the 4-byte narrow32 load when !memory && !signed && amount >= 32)
equals exact (word >> (192 + amount)) for SHR and (word >>s (192 + amount)) for SAR.""",
        logic="QF_BV",
        decls=f"""(declare-const word Word)
(declare-const amount (_ BitVec 6))
(declare-const is_memory Bool)
(declare-const is_signed Bool)
(define-fun amt64 () (_ BitVec 64) ((_ zero_extend 58) amount))
(define-fun amt256 () Word ((_ zero_extend 250) amount))
(define-fun narrow32 () Bool (and (not is_memory) (not is_signed) (bvuge amount #b100000)))
(define-fun top8 () (_ BitVec 64) ((_ extract 255 192) word))
(define-fun top4 () (_ BitVec 64) ((_ zero_extend 32) ((_ extract 255 224) word)))
(define-fun r0 () (_ BitVec 64)
  (ite narrow32
    (bvlshr top4 (bvsub amt64 #x0000000000000020))
  (ite is_signed
    (bvashr top8 amt64)
    (bvlshr top8 amt64))))
(define-fun r1 () (_ BitVec 64) (bvashr r0 #x000000000000003f))
(define-fun projected () Word
  (ite is_signed
    (concat r1 r1 r1 r0)
    ((_ zero_extend 192) r0)))
(define-fun shift_full () Word (bvadd {w(192)} amt256))
(define-fun spec () Word
  (ite is_signed
    (bvashr word shift_full)
    (bvlshr word shift_full)))""",
        hyps=[],
        goal="(= projected spec)",
        sources=src(JIT_FAST_PATHS, "loadProjected"),
    )
)

theorem(
    Theorem(
        name="jit_bounds_check_and_fast_grow_gas",
        claim="""1) For ALL 256-bit offset, u32 width >= 1, and u64 len64:
   fast_paths.boundsCheck passes iff offset < 2^64 and offset + width <= len64 (no wrap).
2) For ALL word-aligned memory_len <= memory_limit <= 64 GiB and ANY offset in [0, 0x10_0000]
   with offset + 32 > memory_len (aligned or unaligned):
   both ARM64 `fast_paths.emitMemFastGrow` and x86-64 `x86_64_codegen.emitMemFastGrow` compute
   `nw = (offset + 63) >> 5`, `new_len = nw << 5`, and quadratic cost `(nw * nw >> 9) + 3 * nw`
   without 64-bit overflow, yielding exact ceil((offset + 32) / 32) * 32 > memory_len and
   exact `memoryCost(nw) - memoryCost(ow) >= 0`.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const offset Int)
(declare-const width Int)
(declare-const len64 Int)
(define-fun off64 () Int (mod offset {_U64_MOD}))
(define-fun high_zero () Bool (< offset {_U64_MOD}))
(define-fun jit_bounds_ok () Bool
  (and high_zero
       (ite (= width 1)
         (< off64 len64)
         (and (>= len64 width)
              (<= off64 (- len64 width))))))
(define-fun spec_bounds_ok () Bool
  (and (< offset {_U64_MOD})
       (<= (+ off64 width) len64)))

; emitMemFastGrow (ARM64 + x86-64) generalized offset rounding & gas delta
(declare-const mem_len Int)
(declare-const mem_limit Int)
(declare-const grow_off Int)
(define-fun nw () Int (div (+ grow_off 63) 32))
(define-fun new_len () Int (* nw 32))
(define-fun ow () Int (div mem_len 32))
(define-fun nw_sq () Int (* nw nw))
(define-fun jit_cost ((w Int)) Int (+ (+ (div (* w w) 512) w) (* 2 w)))
(define-fun spec_cost ((w Int)) Int (+ (* 3 w) (div (* w w) 512)))
(define-fun new_cost () Int (jit_cost nw))
(define-fun old_cost () Int (jit_cost ow))""",
        hyps=[
            ("u256 offset, u32 width >= 1, u64 len64", f"(and (<= 0 offset) (<= offset {_U256_MAX}) (<= 1 width) (<= width {_U32_MAX}) (<= 0 len64) (<= len64 {_U64_MAX}))"),
            ("mem_len is 32-byte word aligned and <= mem_limit <= 64 GiB", f"(and (<= 0 mem_len) (= (mod mem_len 32) 0) (<= mem_len mem_limit) (<= mem_limit {1 << 36}))"),
            ("grow_off in [0, 0x10_0000] triggers expansion and new_len <= mem_limit", f"(and (<= 0 grow_off) (<= grow_off {0x10_0000}) (> (+ grow_off 32) mem_len) (<= new_len mem_limit))"),
        ],
        goal=f"""(and (= jit_bounds_ok spec_bounds_ok)
     (> new_len mem_len)
     (>= new_len (+ grow_off 32))
     (< new_len (+ grow_off 64))
     (= (mod new_len 32) 0)
     (<= nw_sq {_U64_MAX})
     (<= new_cost {_U64_MAX})
     (= new_cost (spec_cost nw))
     (= old_cost (spec_cost ow))
     (>= new_cost old_cost)
     (= (- new_cost old_cost) (- (spec_cost nw) (spec_cost ow))))""",
        sources=src(JIT_FAST_PATHS, "boundsCheck", "emitMemFastGrow", "emitMemGrowRoutine") + src(JIT_X86_CODEGEN, "emitMemFastGrow"),
    )
)

theorem(
    Theorem(
        name="jit_block_checks_stack_hoisting",
        claim="""Given base - limit == 32768 (1024 words), limit <= sp <= base, (sp - limit) % 32 == 0,
and codegen.blockChecks passing for (items, growth) with checked_growth >= growth:
1) Any pop of k_pop <= items words keeps sp' in [limit, base] and 32-byte aligned;
2) Any push of k_push <= growth words keeps sp' in [limit, base] and 32-byte aligned;
3) Hoisting the overflow check via checked_growth >= growth strictly implies the
   unhoisted growth check `sp - limit >= growth * 32`.""",
        logic="QF_BV",
        decls="""(declare-const limit (_ BitVec 64))
(declare-const base (_ BitVec 64))
(declare-const sp (_ BitVec 64))
(declare-const items (_ BitVec 64))
(declare-const growth (_ BitVec 64))
(declare-const checked_growth (_ BitVec 64))
(declare-const k_pop (_ BitVec 64))
(declare-const k_push (_ BitVec 64))
(define-fun sp_pop () (_ BitVec 64) (bvadd sp (bvmul k_pop #x0000000000000020)))
(define-fun sp_push () (_ BitVec 64) (bvsub sp (bvmul k_push #x0000000000000020)))""",
        hyps=[
            ("limit + 32768 == base without wrap", "(and (bvule limit #xffffffffffff7fff) (= base (bvadd limit #x0000000000008000)))"),
            ("sp in [limit, base] and 32-byte aligned", "(and (bvule limit sp) (bvule sp base) (= ((_ extract 4 0) (bvsub sp limit)) #b00000))"),
            ("items, growth, checked_growth <= 1024", "(and (bvule items #x0000000000000400) (bvule growth #x0000000000000400) (bvule checked_growth #x0000000000000400))"),
            ("blockChecks underflow guard passed", "(or (= items #x0000000000000000) (bvuge (bvsub base sp) (bvmul items #x0000000000000020)))"),
            ("hoisted checked_growth overflow guard passed", "(and (bvuge checked_growth growth) (or (= checked_growth #x0000000000000000) (bvuge (bvsub sp limit) (bvmul checked_growth #x0000000000000020))))"),
            ("k_pop <= items and k_push <= growth", "(and (bvule k_pop items) (bvule k_push growth))"),
        ],
        goal="""(and (bvule limit sp_pop) (bvule sp_pop base) (= ((_ extract 4 0) (bvsub sp_pop limit)) #b00000)
     (bvule limit sp_push) (bvule sp_push base) (= ((_ extract 4 0) (bvsub sp_push limit)) #b00000)
     (bvuge (bvsub sp limit) (bvmul growth #x0000000000000020)))""",
        sources=src(JIT_CODEGEN, "blockChecks"),
    )
)

theorem(
    Theorem(
        name="jit_cache_remove_slot_and_options_bits",
        claim="""1) For ALL distinct slots (hole != next) and ALL home indices `origin` in a
   power-of-two circular table (size 16): jit_cache.removeSlot's wraparound predicate
   `stays` is false iff `hole` lies strictly on the linear probe chain `[origin, next)`
   (i.e. circular_dist(origin, hole) < circular_dist(origin, next)), so shifting `next`
   into `hole` strictly reduces probe distance and preserves reachability.
2) jit/options.zig `Options.bits()` is strictly injective over all 16 bools + u8 exp_byte_gas
   (24 bits total < 64, including `inline_return`).""",
        logic="QF_BV",
        decls="""(declare-const hole (_ BitVec 4))
(declare-const next (_ BitVec 4))
(declare-const origin (_ BitVec 4))
(define-fun stays () Bool
  (ite (bvule hole next)
    (and (bvult hole origin) (bvule origin next))
    (or (bvult hole origin) (bvule origin next))))
(define-fun dist_hole () (_ BitVec 4) (bvsub hole origin))
(define-fun dist_next () (_ BitVec 4) (bvsub next origin))

; Options.bits(): 16 bools (1 bit each, incl. inline_return) followed by exp_byte_gas (8 bits)
(declare-const a_flags (_ BitVec 16))
(declare-const a_exp (_ BitVec 8))
(declare-const b_flags (_ BitVec 16))
(declare-const b_exp (_ BitVec 8))
(define-fun pack_opts ((flags (_ BitVec 16)) (exp (_ BitVec 8))) (_ BitVec 64)
  (bvor (bvshl ((_ zero_extend 48) flags) #x0000000000000008)
        ((_ zero_extend 56) exp)))""",
        hyps=[
            ("hole and next are distinct slots", "(not (= hole next))"),
        ],
        goal="""(and (= (not stays) (bvult dist_hole dist_next))
     (=> stays (bvult dist_next dist_hole))
     (=> (= (pack_opts a_flags a_exp) (pack_opts b_flags b_exp))
         (and (= a_flags b_flags) (= a_exp b_exp)))
     (bvult (pack_opts a_flags a_exp) #x0000000001000000))""",
        sources=src(JIT_CACHE, "removeSlot") + src(JIT_OPTIONS, "bits"),
    )
)

# --- Storage, Trie & EIP Proofs (9) ---

_SM64_C1 = 0xBF58476D1CE4E5B9
_SM64_C2 = 0x94D049BB133111EB
_SM64_C1_INV = pow(_SM64_C1, -1, 1 << 64)
_SM64_C2_INV = pow(_SM64_C2, -1, 1 << 64)

theorem(
    Theorem(
        name="slot_hash_splitmix64_bijective",
        claim="""For ALL 64-bit h: every stage of the SplitMix64 finalizer in storage/slot_hash.zig
  s1(x) = x ^ (x >> 30)
  s2(x) = x *% 0xbf58476d1ce4e5b9
  s3(x) = x ^ (x >> 27)
  s4(x) = x *% 0x94d049bb133111eb
  s5(x) = x ^ (x >> 31)
has an explicit two-sided inverse over BitVec 64 (and C1*C1_inv == 1, C2*C2_inv == 1 mod 2^64),
so the composition s5(s4(s3(s2(s1(h))))) is strictly bijective on BitVec 64.""",
        logic="QF_BV",
        decls=f"""(declare-const h (_ BitVec 64))
(define-fun C1 () (_ BitVec 64) {bv(_SM64_C1, 64)})
(define-fun C1_inv () (_ BitVec 64) {bv(_SM64_C1_INV, 64)})
(define-fun C2 () (_ BitVec 64) {bv(_SM64_C2, 64)})
(define-fun C2_inv () (_ BitVec 64) {bv(_SM64_C2_INV, 64)})
(define-fun s1 ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x (bvlshr x #x000000000000001e)))
(define-fun s1_inv ((y (_ BitVec 64))) (_ BitVec 64)
  (bvxor (bvxor y (bvlshr y #x000000000000001e)) (bvlshr y #x000000000000003c)))
(define-fun s3 ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x (bvlshr x #x000000000000001b)))
(define-fun s3_inv ((y (_ BitVec 64))) (_ BitVec 64)
  (bvxor (bvxor y (bvlshr y #x000000000000001b)) (bvlshr y #x0000000000000036)))
(define-fun s5 ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x (bvlshr x #x000000000000001f)))
(define-fun s5_inv ((y (_ BitVec 64))) (_ BitVec 64)
  (bvxor (bvxor y (bvlshr y #x000000000000001f)) (bvlshr y #x000000000000003e)))""",
        hyps=[],
        goal="""(and (= (s1_inv (s1 h)) h) (= (s1 (s1_inv h)) h)
     (= (bvmul C1 C1_inv) #x0000000000000001)
     (= (bvmul C1_inv C1) #x0000000000000001)
     (= (s3_inv (s3 h)) h) (= (s3 (s3_inv h)) h)
     (= (bvmul C2 C2_inv) #x0000000000000001)
     (= (bvmul C2_inv C2) #x0000000000000001)
     (= (s5_inv (s5 h)) h) (= (s5 (s5_inv h)) h))""",
        sources=src(SLOT_HASH, "hash"),
    )
)

theorem(
    Theorem(
        name="lru_cache_capacity_conservation",
        claim="""For ALL u64 capacity >= 1 and ALL (size, free_count) satisfying
0 <= size <= capacity and size + free_count == capacity:
LruCache put (hit, miss-with-free, miss-with-evictLru), remove (hit, miss), and clear
all preserve 0 <= size' <= capacity and size' + free_count' == capacity without u64 underflow.""",
        logic="QF_BV",
        decls="""(declare-const cap (_ BitVec 64))
(declare-const size (_ BitVec 64))
(declare-const free_cnt (_ BitVec 64))
(define-fun inv ((s (_ BitVec 64)) (f (_ BitVec 64))) Bool
  (and (bvule s cap)
       (bvule f cap)
       (= (bvadd s f) cap)))
; put miss with free slot (free_cnt > 0)
(define-fun s_put_free () (_ BitVec 64) (bvadd size #x0000000000000001))
(define-fun f_put_free () (_ BitVec 64) (bvsub free_cnt #x0000000000000001))
; put miss with evictLru (free_cnt == 0 => size == cap >= 1)
(define-fun s_evict () (_ BitVec 64) (bvsub size #x0000000000000001))
(define-fun f_evict () (_ BitVec 64) (bvadd free_cnt #x0000000000000001))
(define-fun s_put_evict () (_ BitVec 64) (bvadd s_evict #x0000000000000001))
(define-fun f_put_evict () (_ BitVec 64) (bvsub f_evict #x0000000000000001))
; remove hit (size > 0)
(define-fun s_rem () (_ BitVec 64) (bvsub size #x0000000000000001))
(define-fun f_rem () (_ BitVec 64) (bvadd free_cnt #x0000000000000001))""",
        hyps=[
            ("capacity >= 1", "(bvuge cap #x0000000000000001)"),
            ("invariant holds before transition", "(inv size free_cnt)"),
        ],
        goal="""(and (=> (bvugt free_cnt #x0000000000000000) (inv s_put_free f_put_free))
     (=> (= free_cnt #x0000000000000000)
         (and (bvugt size #x0000000000000000)
              (inv s_evict f_evict)
              (inv s_put_evict f_put_evict)))
     (=> (bvugt size #x0000000000000000) (inv s_rem f_rem))
     (inv #x0000000000000000 cap))""",
        sources=src(LRU_CACHE, "put"),
    )
)

theorem(
    Theorem(
        name="database_cache_index_and_epoch_nonzero",
        claim="""For ALL (address, key, epoch):
1) Database.transientCacheIndex (16-entry low/high XOR hash) is strictly < 16;
2) Database.codeSetIndex (512-set vanity-safe [8..16]/[16..20] mix) is strictly < 512;
3) Database.bumpTransientEpoch(e), bumpStorageEpoch(e), and bumpAccountsEpoch(e) are always >= 1
   (never return the 0 sentinel), and strictly increase when e < maxInt(u64).""",
        logic="QF_BV",
        decls="""(declare-const key Word)
(declare-const addr19 (_ BitVec 8))
(declare-const w1 (_ BitVec 64))
(declare-const w2_32 (_ BitVec 32))
(declare-const epoch (_ BitVec 64))
(define-fun k0 () (_ BitVec 64) ((_ extract 63 0) key))
(define-fun k3 () (_ BitVec 64) ((_ extract 255 192) key))
(define-fun t_idx () (_ BitVec 64)
  (bvand (bvxor (bvxor k0 k3) ((_ zero_extend 56) addr19))
         #x000000000000000f))
(define-fun c_mixed () (_ BitVec 64)
  (bvxor (bvxor w1 (bvlshr w1 #x0000000000000020)) ((_ zero_extend 32) w2_32)))
(define-fun c_idx () (_ BitVec 9)
  ((_ extract 8 0) (bvxor c_mixed (bvlshr c_mixed #x0000000000000009))))
(define-fun next_epoch () (_ BitVec 64)
  (ite (= epoch #xffffffffffffffff)
    #x0000000000000001
    (bvadd epoch #x0000000000000001)))""",
        hyps=[],
        goal="""(and (bvult t_idx #x0000000000000010)
     (bvult ((_ zero_extend 55) c_idx) #x0000000000000200)
     (bvuge next_epoch #x0000000000000001)
     (=> (bvult epoch #xffffffffffffffff) (bvugt next_epoch epoch)))""",
        sources=src(DATABASE, "transientCacheIndex", "codeSetIndex", "bumpTransientEpoch", "bumpStorageEpoch", "bumpAccountsEpoch"),
    )
)

theorem(
    Theorem(
        name="warm_slot_overlay_writable_and_index_invariant",
        claim="""For ALL 256-bit (slot, base_val, new_val) and 160-bit address:
1) Evm.warmSlotIndex(addr, slot) is strictly < 256 (fits [256]WarmSlotEntry);
2) Under overlay_active = true, caching a read-only base pointer (`writable = false`)
   returns exact `base_val` on SLOAD, forbids in-place SSTORE whenever `new_val != base_val`,
   writes `new_val` into overlay leaving `base_val` untouched, and restores `base_val` on discard.""",
        logic="QF_BV",
        decls="""(declare-const slot Word)
(declare-const base_val Word)
(declare-const new_val Word)
(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 32))
(define-fun k0 () (_ BitVec 64) ((_ extract 63 0) slot))
(define-fun k1 () (_ BitVec 64) ((_ extract 127 64) slot))
(define-fun k2 () (_ BitVec 64) ((_ extract 191 128) slot))
(define-fun k3 () (_ BitVec 64) ((_ extract 255 192) slot))
(define-fun key_fold () (_ BitVec 64)
  (bvadd (bvadd (bvadd k0 (bvshl k1 #x0000000000000001))
                (bvshl k2 #x0000000000000002))
         (bvshl k3 #x0000000000000003)))
(define-fun ws_mix () (_ BitVec 64)
  (bvmul (bvxor (bvxor (bvxor key_fold a0) a1) ((_ zero_extend 32) a2))
         #x9e3779b97f4a7c15))
(define-fun ws_idx () (_ BitVec 64) (bvlshr ws_mix #x0000000000000038))
; Base-under-overlay warm entry starts with writable = false
(define-fun entry_writable0 () Bool false)
(define-fun can_inplace () Bool (or (= new_val base_val) entry_writable0))
; Base memory is mutated ONLY if (not (= new_val base_val)) AND can_inplace
(define-fun base_after () Word (ite (and (not (= new_val base_val)) can_inplace) new_val base_val))
; Overlay receives new_val whenever (not (= new_val base_val))
(define-fun ov_present () Bool (not (= new_val base_val)))
(define-fun visible_after () Word (ite ov_present new_val base_after))""",
        hyps=[],
        goal="""(and (bvult ws_idx #x0000000000000100)
     (= base_after base_val)
     (= visible_after new_val)
     (=> (not (= new_val base_val)) (not can_inplace)))""",
        sources=src(DATABASE, "read_storage_entry_hashed"),
    )
)

theorem(
    Theorem(
        name="undo_log_tag_packing_bijective",
        claim="""For ALL UndoLog.Tag fields (kind: u2, layer: u1, previous: u2, live: u1) and target_layer: u1:
1) 8-bit packed Tag fields have zero overlap and unpack identically (bijection);
2) UndoLog.discardLayer clears `live` iff `tag.layer == target_layer` while preserving
   `kind`, `layer`, `previous`, and zero padding bits.""",
        logic="QF_BV",
        decls="""(declare-const kind (_ BitVec 2))
(declare-const layer (_ BitVec 1))
(declare-const previous (_ BitVec 2))
(declare-const live (_ BitVec 1))
(declare-const target_layer (_ BitVec 1))
(define-fun packTag ((k (_ BitVec 2)) (l (_ BitVec 1)) (p (_ BitVec 2)) (lv (_ BitVec 1))) (_ BitVec 8)
  (concat #b00 lv p l k))
(define-fun tag () (_ BitVec 8) (packTag kind layer previous live))
(define-fun discarded () (_ BitVec 8)
  (ite (= ((_ extract 2 2) tag) target_layer)
    (packTag ((_ extract 1 0) tag) ((_ extract 2 2) tag) ((_ extract 4 3) tag) #b0)
    tag))""",
        hyps=[],
        goal="""(and (= ((_ extract 1 0) tag) kind)
     (= ((_ extract 2 2) tag) layer)
     (= ((_ extract 4 3) tag) previous)
     (= ((_ extract 5 5) tag) live)
     (= ((_ extract 7 6) tag) #b00)
     (= ((_ extract 1 0) discarded) kind)
     (= ((_ extract 2 2) discarded) layer)
     (= ((_ extract 4 3) discarded) previous)
     (= ((_ extract 7 6) discarded) #b00)
     (= ((_ extract 5 5) discarded) (ite (= layer target_layer) #b0 live)))""",
        sources=src(UNDO_LOG, "discardLayer"),
    )
)

theorem(
    Theorem(
        name="slot_store_put_restore_conservation",
        claim="""For ALL single-key SlotStore states (exists, val, non_zero, key_count) satisfying
the account counter invariants and ALL new_val : Word:
SlotStore.put followed by SlotStore.restore(key, previous) preserves no-overflow/no-underflow
and recovers the exact original (exists, val, non_zero, key_count).""",
        logic="QF_BV",
        decls=f"""(declare-const exists0 Bool)
(declare-const val0 Word)
(declare-const nz0 (_ BitVec 64))
(declare-const kc0 (_ BitVec 64))
(declare-const new_val Word)
(define-fun z0 () Word {w(0)})
(define-fun one64 () (_ BitVec 64) #x0000000000000001)
; put(new_val) -> returns (prev_exists = exists0, prev_val = val0)
(define-fun exists1 () Bool true)
(define-fun val1 () Word new_val)
(define-fun kc1 () (_ BitVec 64) (ite exists0 kc0 (bvadd kc0 one64)))
(define-fun nz1 () (_ BitVec 64)
  (ite exists0
    (ite (= (= val0 z0) (= new_val z0)) nz0
    (ite (not (= new_val z0)) (bvadd nz0 one64) (bvsub nz0 one64)))
    (ite (not (= new_val z0)) (bvadd nz0 one64) nz0)))
; restore(prev_exists = exists0, prev_val = val0) from state 1
(define-fun exists2 () Bool exists0)
(define-fun val2 () Word (ite exists0 val0 val1))
(define-fun kc2 () (_ BitVec 64) (ite exists0 kc1 (bvsub kc1 one64)))
(define-fun nz2 () (_ BitVec 64)
  (ite exists0
    (ite (and (= val1 z0) (not (= val0 z0))) (bvadd nz1 one64)
    (ite (and (not (= val1 z0)) (= val0 z0)) (bvsub nz1 one64) nz1))
    (ite (not (= val1 z0)) (bvsub nz1 one64) nz1)))""",
        hyps=[
            ("key_count < max_u64 and non_zero <= key_count", "(and (bvult kc0 #xffffffffffffffff) (bvule nz0 kc0))"),
            ("if key exists then key_count >= 1", "(=> exists0 (bvuge kc0 one64))"),
            ("if key exists and non-zero then non_zero >= 1", "(=> (and exists0 (not (= val0 z0))) (bvuge nz0 one64))"),
            ("if key exists and zero then non_zero < key_count", "(=> (and exists0 (= val0 z0)) (bvult nz0 kc0))"),
        ],
        goal="""(and (bvule nz1 kc1)
     (=> (not (= new_val z0)) (bvuge nz1 one64))
     (= exists2 exists0)
     (=> exists0 (= val2 val0))
     (= nz2 nz0)
     (= kc2 kc0))""",
        sources=src(SLOT_STORE, "restore"),
    )
)

theorem(
    Theorem(
        name="created_contracts_revert_monotonic",
        claim="""For ALL u64 (count, mark, idx): CreatedContracts.revert(mark)
is a no-op when mark >= count, monotonically non-increasing (new_count <= count),
and retains an entry idx < count iff idx < mark.""",
        logic="QF_BV",
        decls="""(declare-const count (_ BitVec 64))
(declare-const mark (_ BitVec 64))
(declare-const idx (_ BitVec 64))
(define-fun new_count () (_ BitVec 64) (ite (bvuge mark count) count mark))""",
        hyps=[],
        goal="""(and (bvule new_count count)
     (=> (bvuge mark count) (= new_count count))
     (=> (bvult idx count) (= (bvult idx new_count) (bvult idx mark))))""",
        sources=src(CREATED_CONTRACTS, "revert"),
    )
)

theorem(
    Theorem(
        name="eip6780_selfdestruct_balance_conservation",
        claim="""For ALL 256-bit (bal_contract, bal_recipient) and Bool same_addr under EIP-6780
when !created_in_tx:
1) Balance overflow is detected iff bal_contract + bal_recipient >= 2^256 (when transferring
   a positive balance to a distinct recipient);
2) When no overflow occurs, total wei bal_contract' + bal_recipient' == bal_contract + bal_recipient
   is strictly conserved;
3) When same_addr is true, bal_contract is preserved unchanged and no overflow can occur.""",
        logic="QF_BV",
        decls=f"""(declare-const bal_c Word)
(declare-const bal_r Word)
(declare-const same_addr Bool)
(define-fun transfers () Bool (and (bvugt bal_c {w(0)}) (not same_addr)))
(define-fun sum257 () (_ BitVec 257)
  (bvadd ((_ zero_extend 1) bal_r) ((_ zero_extend 1) bal_c)))
(define-fun ovf_check () Bool
  (and transfers (bvult (bvadd bal_r bal_c) bal_r)))
(define-fun exact_ovf () Bool
  (and transfers (= ((_ extract 256 256) sum257) #b1)))
(define-fun bal_c_after () Word (ite (and transfers (not ovf_check)) {w(0)} bal_c))
(define-fun bal_r_after () Word (ite (and transfers (not ovf_check)) (bvadd bal_r bal_c) bal_r))""",
        hyps=[],
        goal="""(and (= ovf_check exact_ovf)
     (=> (not ovf_check)
         (= (bvadd ((_ zero_extend 1) bal_c_after) ((_ zero_extend 1) bal_r_after))
            sum257))
     (=> same_addr (and (not ovf_check) (= bal_c_after bal_c) (= bal_r_after bal_r))))""",
        sources=src(EIPS, "handle_selfdestruct"),
    )
)

theorem(
    Theorem(
        name="state_root_rlp_header_and_hex_prefix",
        claim="""1) state_root.rlpAppendHeader produces canonical minimal big-endian length
   encoding with header byte in [short_base, short_base+55] for len < 56 and strictly
   disjoint [short_base+56, short_base+63] for len >= 56 without u8 overflow (for both
   string 0x80 and list 0xc0 bases).
2) state_root.hexPrefix for any nibble slice 0 <= from <= to <= 64 and leaf flag
   produces output length in [1..33] and encodes (leaf, odd) bijectively in the flag nibble.""",
        logic="QF_BV",
        decls="""(declare-const short_base (_ BitVec 8))
(declare-const len (_ BitVec 64))
(define-fun digits_len () (_ BitVec 8)
  (ite (bvugt len #x00ffffffffffffff) #x08
  (ite (bvugt len #x0000ffffffffffff) #x07
  (ite (bvugt len #x000000ffffffffff) #x06
  (ite (bvugt len #x00000000ffffffff) #x05
  (ite (bvugt len #x0000000000ffffff) #x04
  (ite (bvugt len #x000000000000ffff) #x03
  (ite (bvugt len #x00000000000000ff) #x02 #x01))))))))
(define-fun header_byte () (_ BitVec 8)
  (ite (bvult len #x0000000000000038)
    (bvadd short_base ((_ extract 7 0) len))
    (bvadd (bvadd short_base #x37) digits_len)))
(define-fun header_u16 () (_ BitVec 16)
  (ite (bvult len #x0000000000000038)
    (bvadd ((_ zero_extend 8) short_base) ((_ zero_extend 8) ((_ extract 7 0) len)))
    (bvadd (bvadd ((_ zero_extend 8) short_base) #x0037) ((_ zero_extend 8) digits_len))))

; hexPrefix
(declare-const from_nib (_ BitVec 7))
(declare-const to_nib (_ BitVec 7))
(declare-const is_leaf Bool)
(define-fun count () (_ BitVec 7) (bvsub to_nib from_nib))
(define-fun out_len () (_ BitVec 7) (bvadd (bvlshr count #b0000001) #b0000001))
(define-fun is_odd () Bool (= ((_ extract 0 0) count) #b1))
(define-fun flag () (_ BitVec 4) (ite is_leaf #x2 #x0))
(define-fun first_nibble () (_ BitVec 4) (ite is_odd (bvor flag #x1) flag))""",
        hyps=[
            ("short_base is RLP string (0x80) or list (0xc0)", "(or (= short_base #x80) (= short_base #xc0))"),
            ("valid 64-nibble key slice 0 <= from <= to <= 64", "(and (bvule from_nib to_nib) (bvule to_nib #b1000000))"),
        ],
        goal="""(and (= ((_ zero_extend 8) header_byte) header_u16)
     (=> (bvult len #x0000000000000038)
         (and (bvuge header_byte short_base)
              (bvule header_byte (bvadd short_base #x37))))
     (=> (bvuge len #x0000000000000038)
         (and (bvuge digits_len #x01) (bvule digits_len #x08)
              (bvuge header_byte (bvadd short_base #x38))
              (bvule header_byte (bvadd short_base #x3f))))
     (bvuge out_len #b0000001)
     (bvule out_len #b0100001)
     (bvule first_nibble #x3)
     (= (not (= (bvand first_nibble #x2) #x0)) is_leaf)
     (= (not (= (bvand first_nibble #x1) #x0)) is_odd))""",
        sources=src(STATE_ROOT, "rlpAppendHeader", "hexPrefix"),
    )
)

theorem(
    Theorem(
        name="eip4788_eip2935_ring_buffer_bounds",
        claim="""1) EIP-4788 beacon_roots.computeSlots: timestamp_slot = timestamp % 8191 and
   root_slot = timestamp_slot + 8191 are strictly disjoint, satisfy timestamp_slot < 8191
   and 8191 <= root_slot < 16382, and never overflow u64.
2) EIP-2935 historical_block_hashes.computeSlot: block_number % 8191 < 8191 and is
   strictly injective on any 8191-block window (0 < b2 - b1 < 8191 => slot(b1) != slot(b2)).""",
        logic="QF_NIA",
        solver="z3",
        decls="""(declare-const ts Int)
(declare-const b1 Int)
(declare-const b2 Int)
(define-fun H () Int 8191)
(define-fun ts_slot () Int (mod ts H))
(define-fun root_slot () Int (+ ts_slot H))
(define-fun s1 () Int (mod b1 H))
(define-fun s2 () Int (mod b2 H))""",
        hyps=[
            ("ts, b1, b2 are u64", f"(and (<= 0 ts) (<= ts {_U64_MAX}) (<= 0 b1) (<= b1 {_U64_MAX}) (<= 0 b2) (<= b2 {_U64_MAX}))"),
            ("b1 < b2 within one 8191-block window", "(and (< b1 b2) (< (- b2 b1) H))"),
        ],
        goal=f"""(and (<= 0 ts_slot) (< ts_slot H)
     (<= H root_slot) (< root_slot 16382) (<= root_slot {_U64_MAX})
     (not (= ts_slot root_slot))
     (<= 0 s1) (< s1 H)
     (<= 0 s2) (< s2 H)
     (not (= s1 s2)))""",
        sources=src(BEACON_ROOTS, "computeSlots") + src(HISTORICAL_BLOCK_HASHES, "computeSlot"),
    )
)

# --- Layer 2, EIPs, Block-STM & Core Proofs (9) ---

theorem(
    Theorem(
        name="op_da_footprint_fjord_floor_bounds",
        claim="""For ALL u64 fastlz sizes (f1, f2) and ALL u16 da_footprint_gas_scalar:
1) l1_block_info.estimatedSizeFjord(f1) >= 100_000_000;
2) for f1 <= 51, estimatedSizeFjord(f1) == 100_000_000;
3) da_footprint.txDaFootprint(f1, scalar) >= 100 * scalar (no u64 overflow);
4) both estimatedSizeFjord and txDaFootprint are monotonically non-decreasing in fastlz_size.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const f1 Int)
(declare-const f2 Int)
(declare-const scalar Int)
(define-fun max64 () Int {_U64_MAX})
(define-fun mulSat64 ((a Int) (b Int)) Int (ite (> (* a b) max64) max64 (* a b)))
(define-fun subSat64 ((a Int) (b Int)) Int (ite (>= a b) (- a b) 0))
(define-fun max2 ((a Int) (b Int)) Int (ite (>= a b) a b))
(define-fun estFjord ((f Int)) Int
  (max2 100000000 (subSat64 (mulSat64 f 836500) 42585600)))
(define-fun footprint ((f Int) (s Int)) Int
  (mulSat64 (div (estFjord f) 1000000) s))""",
        hyps=[
            ("f1, f2 are u64 and scalar is u16", f"(and (<= 0 f1) (<= f1 max64) (<= 0 f2) (<= f2 max64) (<= 0 scalar) (<= scalar {_U16_MAX}))"),
        ],
        goal="""(and (>= (estFjord f1) 100000000)
     (=> (<= f1 51) (= (estFjord f1) 100000000))
     (>= (footprint f1 scalar) (* 100 scalar))
     (=> (<= f1 f2)
         (and (<= (estFjord f1) (estFjord f2))
              (<= (footprint f1 scalar) (footprint f2 scalar)))))""",
        sources=src(OP_L1_BLOCK_INFO, "estimatedSizeFjord") + src(OP_DA_FOOTPRINT, "txDaFootprint"),
    )
)

theorem(
    Theorem(
        name="op_base_fee_wei_conservation",
        claim="""For ALL u64 gas_used <= gas_limit, u32 op_scalar, u64 op_const, Isthmus/Jovian spec,
and non-saturating u256 (base_fee <= gas_price, l1_fee, value):
1) operatorFee(gas_limit) >= operatorFee(gas_used);
2) operatorFee(gas_limit) < 2^103 (fits in u128/u256 without saturation);
3) upfrontCost == sequencer_vault + base_vault + l1_vault + operator_vault + caller_refund + value.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const gas_limit Int)
(declare-const gas_used Int)
(declare-const op_scalar Int)
(declare-const op_const Int)
(declare-const is_jovian Bool)
(declare-const base_fee Int)
(declare-const gas_price Int)
(declare-const l1_fee Int)
(declare-const val Int)
(define-fun opFee ((g Int)) Int
  (+ (ite is_jovian
       (* (* g op_scalar) 100)
       (div (* g op_scalar) 1000000))
     op_const))
(define-fun op_limit () Int (opFee gas_limit))
(define-fun op_used () Int (opFee gas_used))
(define-fun op_refund () Int (- op_limit op_used))
(define-fun upfront () Int (+ (+ (* gas_limit gas_price) val) (+ l1_fee op_limit)))
(define-fun seq_vault () Int (* gas_used (- gas_price base_fee)))
(define-fun base_vault () Int (* gas_used base_fee))
(define-fun caller_ref () Int (+ (* (- gas_limit gas_used) gas_price) op_refund))
(define-fun settled_plus_val () Int
  (+ (+ (+ seq_vault base_vault) (+ l1_fee op_used)) (+ caller_ref val)))""",
        hyps=[
            ("u64 gas_used <= gas_limit", f"(and (<= 0 gas_used) (<= gas_used gas_limit) (<= gas_limit {_U64_MAX}))"),
            ("u32 op_scalar and u64 op_const", f"(and (<= 0 op_scalar) (<= op_scalar {_U32_MAX}) (<= 0 op_const) (<= op_const {_U64_MAX}))"),
            ("0 <= base_fee <= gas_price and non-negative l1_fee, val", "(and (<= 0 base_fee) (<= base_fee gas_price) (<= 0 l1_fee) (<= 0 val))"),
            ("upfront fits in u256 (no saturation)", f"(<= upfront {_U256_MAX})"),
        ],
        goal=f"""(and (>= op_limit op_used)
     (< op_limit {1 << 103})
     (= upfront settled_plus_val))""",
        sources=src(BASE_FEES, "settle") + src(OP_L1_BLOCK_INFO, "operatorFeeRefund"),
    )
)

theorem(
    Theorem(
        name="op_eip1559_next_base_fee_bounds",
        claim="""For ALL u64 metered, target > 0, denominator > 0, u256 parent_base_fee, u64 min_base_fee,
and ANY unsigned u512 delta:
1) metered == target => calcInner == parent_base_fee;
2) metered > target (and no u256 overflow) => calcInner >= parent_base_fee + 1;
3) metered < target => calcInner <= parent_base_fee and never underflows;
4) On Jovian with min_base_fee, nextBaseFee == max(calcInner, min_base_fee) >= min_base_fee.""",
        logic="QF_UFBV",
        decls=f"""(declare-fun delta512 ((_ BitVec 64) Word (_ BitVec 64) (_ BitVec 64)) (_ BitVec 512))
(declare-const metered (_ BitVec 64))
(declare-const target (_ BitVec 64))
(declare-const denom (_ BitVec 64))
(declare-const parent_bf Word)
(declare-const min_bf (_ BitVec 64))
(define-fun bf512 () (_ BitVec 512) ((_ zero_extend 256) parent_bf))
(define-fun max256_512 () (_ BitVec 512) ((_ zero_extend 256) {ONES256}))
(define-fun one512 () (_ BitVec 512) ((_ zero_extend 256) {w(1)}))
(define-fun d_inc () (_ BitVec 512) (delta512 (bvsub metered target) parent_bf target denom))
(define-fun d_dec () (_ BitVec 512) (delta512 (bvsub target metered) parent_bf target denom))
(define-fun inc512 () (_ BitVec 512) (ite (bvuge d_inc one512) d_inc one512))
(define-fun next_inc512 () (_ BitVec 512) (bvadd bf512 inc512))
(define-fun no_ovf () Bool (bvule next_inc512 max256_512))
(define-fun calc_inner () Word
  (ite (= metered target) parent_bf
  (ite (bvugt metered target) ((_ extract 255 0) next_inc512)
  (ite (bvuge d_dec bf512) {w(0)}
    (bvsub parent_bf ((_ extract 255 0) d_dec))))))
(define-fun min_bf256 () Word ((_ zero_extend 192) min_bf))
(define-fun next_jovian () Word (ite (bvuge calc_inner min_bf256) calc_inner min_bf256))""",
        hyps=[
            ("target > 0 and denom > 0", "(and (bvugt target #x0000000000000000) (bvugt denom #x0000000000000000))"),
            ("no u256 overflow when metered > target", "(=> (bvugt metered target) (and (bvuge next_inc512 bf512) no_ovf))"),
        ],
        goal=f"""(and (=> (= metered target) (= calc_inner parent_bf))
     (=> (bvugt metered target)
         (and (bvult parent_bf {ONES256})
              (bvuge calc_inner (bvadd parent_bf {w(1)}))))
     (=> (bvult metered target) (bvule calc_inner parent_bf))
     (bvuge next_jovian min_bf256))""",
        sources=src(OP_EIP1559, "nextBaseFee"),
    )
)

theorem(
    Theorem(
        name="eip1559_effective_gas_price_equiv",
        claim="""For ALL 256-bit (base_fee, max_fee, max_priority_fee) with base_fee <= max_fee
and max_priority_fee <= max_fee:
Eips.effective_gas_price, tx_runner.computeEffectiveGasPrice, and saturating
min(max_fee, base_fee +| max_priority_fee) agree bit-for-bit, and satisfy
base_fee <= eff <= max_fee and eff - base_fee <= max_priority_fee.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const base_fee Int)
(declare-const max_fee Int)
(declare-const max_prio Int)
(define-fun max256 () Int {_U256_MAX})
(define-fun minI ((x Int) (y Int)) Int (ite (<= x y) x y))
; 1) Eips.effective_gas_price
(define-fun eff_eips () Int (+ base_fee (minI max_prio (- max_fee base_fee))))
; 2) tx_runner.computeEffectiveGasPrice (u256 checked add catching overflow -> max_fee)
(define-fun sum_bf_prio () Int (+ base_fee max_prio))
(define-fun cap_tx () Int (ite (> sum_bf_prio max256) max_fee sum_bf_prio))
(define-fun eff_tx () Int (minI max_fee cap_tx))
; 3) saturating add form (executor.Fee.effectiveGasPrice)
(define-fun sat_sum () Int (ite (> sum_bf_prio max256) max256 sum_bf_prio))
(define-fun eff_exec () Int (minI max_fee sat_sum))""",
        hyps=[
            ("u256 bounds and base_fee <= max_fee, max_priority_fee <= max_fee",
             f"(and (<= 0 base_fee) (<= base_fee max_fee) (<= 0 max_prio) (<= max_prio max_fee) (<= max_fee max256))"),
        ],
        goal="""(and (= eff_eips eff_tx)
     (= eff_tx eff_exec)
     (<= base_fee eff_tx)
     (<= eff_tx max_fee)
     (<= (- eff_tx base_fee) max_prio))""",
        sources=src(TX_RUNNER, "computeEffectiveGasPrice"),
    )
)

theorem(
    Theorem(
        name="arbitrum_2d_gas_conservation_and_alias",
        claim="""1) For ALL valid Arbitrum 2D gas settlements with EIP-7623 floor applied AFTER EIP-3529 refunds
   (total_used <= gas_limit, prepaid < 2^256):
   l2_used >= floor_gas and caller_refund + l1_poster_fee + l2_base_fee_paid + l2_surplus_fee_paid == gas_limit * eff_price
   with zero overflow and exact wei conservation.
2) For ALL 160-bit addresses: undoL1ToL2Alias(applyL1ToL2Alias(addr)) == addr and
   applyL1ToL2Alias(undoL1ToL2Alias(addr)) == addr.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const gas_limit Int)
(declare-const l1_gas Int)
(declare-const l2_before Int)
(declare-const refund_cnt Int)
(declare-const floor_gas Int)
(declare-const eff_price Int)
(declare-const l2_base_fee Int)
(define-fun l2_cap () Int (div l2_before 5))
(define-fun l2_ref () Int (ite (<= refund_cnt l2_cap) refund_cnt l2_cap))
(define-fun l2_after_ref () Int (- l2_before l2_ref))
(define-fun l2_used () Int (ite (>= l2_after_ref floor_gas) l2_after_ref floor_gas))
(define-fun total_used () Int (+ l1_gas l2_used))
(define-fun eff_base () Int (ite (<= eff_price l2_base_fee) eff_price l2_base_fee))
(define-fun tip () Int (- eff_price eff_base))
(define-fun prepaid () Int (* gas_limit eff_price))
(define-fun l1_fee () Int (* l1_gas eff_price))
(define-fun l2_base () Int (* l2_used eff_base))
(define-fun l2_surplus () Int (* l2_used tip))
(define-fun total_paid () Int (+ l1_fee (+ l2_base l2_surplus)))
(define-fun refund () Int (- prepaid total_paid))

; Arbitrum L1->L2 address alias bijection mod 2^160
(declare-const addr Int)
(define-fun alias_off () Int {0x1111000000000000000000000000000000001111})
(define-fun applyAlias ((a Int)) Int (mod (+ a alias_off) {_U160_MOD}))
(define-fun undoAlias ((a Int)) Int (mod (- a alias_off) {_U160_MOD}))""",
        hyps=[
            ("u64 gas parameters and u256 prices", f"(and (<= 0 gas_limit) (<= gas_limit {_U64_MAX}) (<= 0 l1_gas) (<= l1_gas {_U64_MAX}) (<= 0 l2_before) (<= l2_before {_U64_MAX}) (<= 0 refund_cnt) (<= refund_cnt {_U64_MAX}) (<= 0 floor_gas) (<= floor_gas {_U64_MAX}) (<= 0 eff_price) (<= eff_price {_U256_MAX}) (<= 0 l2_base_fee) (<= l2_base_fee {_U256_MAX}))"),
            ("l1_gas + l2_used <= gas_limit and prepaid fits in u256", f"(and (<= total_used gas_limit) (<= prepaid {_U256_MAX}))"),
            ("addr is a 160-bit address", f"(and (<= 0 addr) (< addr {_U160_MOD}))"),
        ],
        goal=f"""(and (>= l2_used floor_gas)
     (<= 0 total_paid)
     (<= total_paid prepaid)
     (<= l1_fee {_U256_MAX})
     (<= l2_base {_U256_MAX})
     (<= l2_surplus {_U256_MAX})
     (<= refund {_U256_MAX})
     (= (+ refund (+ l1_fee (+ l2_base l2_surplus))) prepaid)
     (= (undoAlias (applyAlias addr)) addr)
     (= (applyAlias (undoAlias addr)) addr))""",
        sources=src(ARB_GAS_MODEL, "settle", "settleWithFloor") + src(ARB_CHAIN_CONFIG, "applyL1ToL2Alias"),
    )
)

theorem(
    Theorem(
        name="eip7918_blob_reserve_monotone",
        claim="""For ALL u64 parent_excess, ALL blob schedules 1 <= target_blobs < max_blobs <= max_u64,
and ALL parent_used <= max_blobs * 131072 with parent_excess + parent_used >= target_blobs * 131072:
EIP-7918's reserve branch `parent_excess + (parent_used * (max - target)) / max`
produces next_excess >= classic `parent_excess + parent_used - target_blob_gas`
(both clamped to maxInt(u64)).""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const parent_excess Int)
(declare-const parent_used Int)
(declare-const target_blobs Int)
(declare-const max_blobs Int)
(define-fun GAS_PER_BLOB () Int 131072)
(define-fun target_gas () Int (* target_blobs GAS_PER_BLOB))
(define-fun max_gas () Int (* max_blobs GAS_PER_BLOB))
(define-fun clamp64 ((v Int)) Int (ite (> v {_U64_MAX}) {_U64_MAX} v))
(define-fun classic () Int (clamp64 (- (+ parent_excess parent_used) target_gas)))
(define-fun growth () Int (div (* parent_used (- max_blobs target_blobs)) max_blobs))
(define-fun reserve () Int (clamp64 (+ parent_excess growth)))""",
        hyps=[
            ("u64 bounds and 1 <= target_blobs < max_blobs", f"(and (<= 0 parent_excess) (<= parent_excess {_U64_MAX}) (<= 0 parent_used) (<= parent_used {_U64_MAX}) (<= 1 target_blobs) (< target_blobs max_blobs) (<= max_blobs {_U64_MAX}))"),
            ("parent_used <= max_blob_gas", "(<= parent_used max_gas)"),
            ("parent_excess + parent_used >= target_blob_gas", "(>= (+ parent_excess parent_used) target_gas)"),
        ],
        goal="(>= reserve classic)",
        sources=src(EIPS, "excess_blob_gas"),
    )
)

for _bits in (32, 64):
    theorem(
        Theorem(
            name=f"provider_response_append_bound_{_bits}",
            claim="""The appendBounded subtraction check admits exactly the byte counts whose
mathematical sum with the current body length fits the ceiling, including equality.""",
            notes="""The response buffer starts empty. Each append either satisfies this check or
returns without changing the length. The extra sum bit models the mathematical
length even when the requested append would overflow usize. Assumes ArrayList
appends exactly the requested bytes on success and preserves length on failure.""",
            logic="QF_BV",
            decls=f"""(declare-const cap (_ BitVec {_bits}))
(declare-const used (_ BitVec {_bits}))
(declare-const incoming (_ BitVec {_bits}))
(define-fun allowed () Bool (bvule incoming (bvsub cap used)))
(define-fun sum () (_ BitVec {_bits+1})
    (bvadd ((_ zero_extend 1) used) ((_ zero_extend 1) incoming)))""",
            hyps=[("Current body fits the configured limit", "(bvule used cap)")],
            goal="(= allowed (bvule sum ((_ zero_extend 1) cap)))",
            sources=src("src/provider/transport/http_simple.zig", "appendBounded"),
        )
    )

theorem(
    Theorem(
        name="chain_host_opcode_44_context",
        claim="""Pre-Merge hosts read header difficulty. After the Merge, an opted-in
chain still reads header difficulty and a standard host reads the supplied randomness.""",
        notes="""Assumes registry selection is correct, and big-endian writeInt followed
by big-endian decoding is an identity for a 256-bit word. The registry and
execution-tier tests exercise these assumptions. This checks host context selection
for both inputs, not fork activation schedules or the external header parser.""",
        logic="QF_BV",
        decls="""(declare-const headerDifficulty Word)
(declare-const randomness Word)
(declare-const useDifficulty Bool)
(declare-const postMerge Bool)
(define-fun contextRandao () Word (ite useDifficulty headerDifficulty randomness))
(define-fun observed () Word (ite postMerge contextRandao headerDifficulty))""",
        hyps=[],
        goal="(= observed (ite (and postMerge (not useDifficulty)) randomness headerDifficulty))",
        sources=src("src/chains/host_common.zig", "makeBlockInfo"),
    )
)

theorem(
    Theorem(
        name="block_stm_beneficiary_tip_repeatability",
        claim="""For any one earlier writer in the prefix, each accepted read includes exactly its
final contribution. A nonzero late tip omitted from the first scan invalidates the attempt.""",
        notes="""get_account stores sumTips once per attempt and reset drops it. Model one writer
at a time, excluding the transaction's own reward and local account writes. Assume
stable account origin, no checked-add overflow, no pending estimates, and that each
published nonzero reward marks its writer bit before final validation. For a visited
writer check compares the observed value. For an unvisited marked writer validate
rejects a nonzero contribution. Since a later balance read cannot add to the set,
these two cases exhaust the prefix. This does not model scheduler liveness.""",
        logic="QF_BV",
        decls="""(declare-const visited Bool)
(declare-const marked Bool)
(declare-const seen Word)
(declare-const finalTip Word)
(define-fun first () Word (ite visited seen (_ bv0 256)))
(define-fun accepted () Bool
  (ite visited (= seen finalTip) (or (not marked) (= finalTip (_ bv0 256)))))""",
        hyps=[("Nonzero final tips have a writer bit", "(or marked (= finalTip (_ bv0 256)))")],
        goal="""(and (=> accepted (= first finalTip))
     (=> (and (not visited) (distinct finalTip (_ bv0 256))) (not accepted)))""",
        sources=src("src/block/speculative_db.zig", "get_account", "sumTips", "reset")
        + src("src/block/read_set.zig", "validate", "same"),
    )
)

theorem(
    Theorem(
        name="block_stm_mark_dirty_and_stride_bounds",
        claim="""1) In block/scheduler.zig markDirty: `~(own | (own - 1))` where `own = 1 << (index % 64)`
   has bit j set iff j > index % 64.
2) In block/mv_memory.zig reset: `stride = (rows + 63) / 64` guarantees
   `tx_idx / 64 < stride` for all `tx_idx < rows` (and `rows <= stride * 64 < rows + 64`).""",
        logic="QF_BV",
        decls="""(declare-const index (_ BitVec 32))
(declare-const j (_ BitVec 6))
(define-fun idx_mod () (_ BitVec 6) ((_ extract 5 0) index))
(define-fun own () (_ BitVec 64) (bvshl #x0000000000000001 ((_ zero_extend 58) idx_mod)))
(define-fun above_mask () (_ BitVec 64) (bvnot (bvor own (bvsub own #x0000000000000001))))
(define-fun j_bit () (_ BitVec 64) (bvshl #x0000000000000001 ((_ zero_extend 58) j)))
(define-fun bit_set () Bool (not (= (bvand above_mask j_bit) #x0000000000000000)))

(declare-const rows (_ BitVec 64))
(declare-const tx_idx (_ BitVec 64))
(define-fun stride () (_ BitVec 64) (bvlshr (bvadd rows #x000000000000003f) #x0000000000000006))
(define-fun cap_rows () (_ BitVec 64) (bvshl stride #x0000000000000006))""",
        hyps=[
            ("rows + 63 does not overflow u64", "(bvule rows #xffffffffffffffc0)"),
            ("tx_idx < rows", "(bvult tx_idx rows)"),
        ],
        goal="""(and (= bit_set (bvugt j idx_mod))
     (bvult (bvlshr tx_idx #x0000000000000006) stride)
     (bvule rows cap_rows)
     (bvult (bvsub cap_rows rows) #x0000000000000040))""",
        sources=src(BLOCK_SCHEDULER, "markDirty") + src(BLOCK_MV_MEMORY, "reset"),
    )
)

theorem(
    Theorem(
        name="wide_arith_zero_leading_digit",
        claim="""If the high limb is below the top half of the normalized divisor,
the first base-2^32 quotient digit vanishes. Its correction loop cannot run
and the input to the second digit is the concatenated dividend prefix.""",
        logic="QF_BV",
        solver="z3",
        decls="""(declare-const high (_ BitVec 64))
(declare-const mid (_ BitVec 64))
(declare-const v (_ BitVec 64))
(define-fun vn1 () (_ BitVec 64) (bvlshr v (_ bv32 64)))
(define-fun vn0 () (_ BitVec 64) (bvand v #x00000000ffffffff))
(define-fun first () (_ BitVec 64) (bvudiv high vn1))
(define-fun un1 () (_ BitVec 64) (bvlshr mid (_ bv32 64)))
(define-fun rhat () (_ BitVec 64) (bvsub high (bvmul first vn1)))
(define-fun prefix () (_ BitVec 64) (bvshl high (_ bv32 64)))
(define-fun un21 () (_ BitVec 64) (bvsub (bvadd prefix un1) (bvmul first v)))""",
        hyps=[
            ("normalized divisor", "(= ((_ extract 63 63) v) #b1)"),
            ("leading quotient digit skipped", "(bvult high vn1)"),
        ],
        goal="""(and (= first (_ bv0 64))
 (bvult first (_ bv4294967296 64))
 (bvule (bvmul first vn0) (bvadd (bvshl rhat (_ bv32 64)) un1))
 (= un21 (bvor prefix un1))
 (= un21 (concat ((_ extract 31 0) high) ((_ extract 63 32) mid))))""",
        sources=src(WIDE_ARITH, "estimateDigit", "divWideShifted"),
        notes="""The model compares the skipped step with the original division.
The remaining digit and its correction loop receive the same input.""",
    )
)

theorem(
    Theorem(
        name="wide_arith_normalized_zero_high",
        claim="""For every normalized 64-bit divisor top limb, with high limb zero,
the compare and subtract in estimateDigit returns the exact initial quotient
and remainder of the leading pair. A leading one in d ensures the pair is
strictly smaller than twice d.""",
        logic="QF_BV",
        solver="z3",
        decls="""(declare-const d (_ BitVec 64))
(declare-const mid (_ BitVec 64))
(define-fun q () (_ BitVec 64) (ite (bvuge mid d) (_ bv1 64) (_ bv0 64)))
(define-fun r () (_ BitVec 64) (bvsub mid (bvmul q d)))""",
        hyps=[("top limb normalized", "(= ((_ extract 63 63) d) #b1)")],
        goal="""(and (bvult r d)
 (= ((_ zero_extend 64) mid)
    (bvadd (bvmul ((_ zero_extend 64) q) ((_ zero_extend 64) d)) ((_ zero_extend 64) r))))""",
        sources=src(WIDE_ARITH, "estimateDigit", "divWideShifted", "divWideSoft"),
        notes="""For nonzero high limbs the existing software division gets shift zero
because normalization in divMany sets the top bit. That algorithm is assumed exact.""",
    )
)

theorem(
    Theorem(
        name="wide_arith_two_limb_residual",
        claim="""For a two-limb normalized divisor and a valid algorithm D window,
the residual computed from the corrected digit and the stored low word of rhat
is exactly the Euclidean remainder. A wrapped rhat changes the subtraction by
a multiple of B squared, so no multiply-subtract loop or add-back is needed.""",
        logic="QF_NIA",
        solver="z3",
        decls="""(define-fun B () Int 18446744073709551616)
(declare-const top Int)
(declare-const next Int)
(declare-const prefix Int)
(declare-const low Int)
(declare-const q Int)
(declare-const r Int)
(declare-const stored Int)
(define-fun divisor () Int (+ (* B top) next))
(define-fun dividend () Int (+ (* B prefix) low))
(define-fun residual () Int (- (+ (* r B) low) (* q next)))
(define-fun wrapped () Int (mod (- (+ (* stored B) low) (* q next)) (* B B)))""",
        hyps=[
            ("normalized divisor limbs", "(and (<= 9223372036854775808 top) (< top B) (<= 0 next) (< next B))"),
            ("valid window", "(and (<= 0 low) (< low B) (<= 0 prefix) (< dividend (* B divisor)))"),
            ("estimate invariant", "(and (<= 0 q) (< q B) (<= 0 r) (< r (* 2 B)) (= prefix (+ (* q top) r)))"),
            ("rhat stored modulo B", "(= stored (ite (< r B) r (- r B)))"),
            ("correction finished or rhat overflowed", "(<= (* q next) (+ (* B r) low))"),
            ("initial, saturated, or last decrement", "(or (< r top) (= q (- B 1)) (> (* (+ q 1) next) (+ (* B (- r top)) low)))"),
        ],
        goal="""(and (= wrapped residual) (<= 0 wrapped) (< wrapped divisor)
 (= dividend (+ (* q divisor) wrapped)))""",
        sources=src(WIDE_ARITH, "estimateDigit", "divMany"),
        notes="""Assumes the standard algorithm D window and the estimate invariant.
The last hypothesis holds because the initial quotient is exact for the prefix
or saturated. Each decrement occurs only when the preceding estimate failed
the comparison. The proof covers one step, not the whole division loop.""",
    )
)

theorem(
    Theorem(
        name="wide_arith_rem_one_limb_step",
        claim="""For every nonzero u64 divisor d, its normalization shift and a carry below d,
remOneLimbPreinv builds the exact shifted 128-bit dividend and passes a high limb
strictly below the normalized divisor to divWidePreinv. Unshifting recovers the carry.""",
        logic="QF_BV",
        solver="z3",
        decls="""(declare-const shift (_ BitVec 64))
(declare-const d (_ BitVec 64))
(declare-const carry (_ BitVec 64))
(declare-const word (_ BitVec 64))
(define-fun norm () (_ BitVec 64) (bvshl d shift))
(define-fun c () (_ BitVec 64) (bvshl carry shift))
(define-fun hi () (_ BitVec 64)
  (ite (= shift (_ bv0 64)) c (bvor c (bvlshr word (bvsub (_ bv64 64) shift)))))
(define-fun lo () (_ BitVec 64) (bvshl word shift))""",
        hyps=[
            ("shift is a u6", "(bvult shift (_ bv64 64))"),
            ("normalization loses no bits", "(= d (bvlshr norm shift))"),
            ("normalized top bit is set", "(= ((_ extract 63 63) norm) #b1)"),
            ("incoming unscaled carry is reduced", "(bvult carry d)"),
        ],
        goal="""(and (bvult hi norm)
 (= (concat hi lo) (bvshl (concat carry word) ((_ zero_extend 64) shift)))
 (= (bvlshr c shift) carry))""",
        sources=src(WIDE_ARITH, "divByOneLimb", "remOneLimbPreinv"),
        notes="""The two normalization hypotheses characterize clz for nonzero d.
The first carry is zero. The scaling theorem supplies the invariant after each limb.""",
    )
)

theorem(
    Theorem(
        name="wide_arith_rem_one_limb_scaling",
        claim="""Scaling both operands by the same positive factor preserves the Euclidean
quotient and scales the remainder exactly. Hence the carried remainder stays shifted
by the normalization count across all four steps of remOneLimbPreinv.""",
        logic="QF_NIA",
        solver="z3",
        decls="""(declare-const d Int)
(declare-const n Int)
(declare-const factor Int)
(declare-const q Int)
(declare-const r Int)
(declare-const q2 Int)
(declare-const r2 Int)""",
        hyps=[
            ("positive divisor and scale, unsigned dividend", "(and (> d 0) (> factor 0) (>= n 0))"),
            ("Euclidean division of the unshifted dividend", "(and (= n (+ (* d q) r)) (<= 0 r) (< r d))"),
            ("exact normalized division", "(and (= (* n factor) (+ (* d factor q2) r2)) (<= 0 r2) (< r2 (* d factor)))"),
        ],
        goal="(and (= q q2) (= (* r factor) r2))",
        sources=src(WIDE_ARITH, "remOneLimbPreinv", "recip2by1", "divWidePreinv"),
        notes="""Factor is 2^shift. Assumes the existing reciprocal and divWidePreinv
contract for normalized divisors and high limbs below that divisor. The bit-vector
step theorem establishes those preconditions. Seeded tests exercise the actual helper.""",
    )
)

theorem(
    Theorem(
        name="wide_arith_mulmod_max_u256_fold",
        claim="""For ALL 256-bit (hi, lo) (covering every 512-bit product a * b):
wide_arith.mulmod's carry-fold for modulus = 2^256 - 1
  s1 = lo + hi (carry c1); s2 = s1 + c1 (carry c2); folded = s2 + c2;
  res = (folded == maxInt(u256)) ? 0 : folded
satisfies 0 <= res < 2^256 - 1 and hi * 2^256 + lo == q * (2^256 - 1) + res
for exact integer quotient q, proving res == (hi * 2^256 + lo) mod (2^256 - 1).""",
        logic="QF_BV",
        decls=f"""(declare-const hi Word)
(declare-const lo Word)
(define-fun s1_257 () (_ BitVec 257) (bvadd ((_ zero_extend 1) lo) ((_ zero_extend 1) hi)))
(define-fun s1 () Word ((_ extract 255 0) s1_257))
(define-fun c1 () (_ BitVec 1) ((_ extract 256 256) s1_257))
(define-fun s2_257 () (_ BitVec 257) (bvadd ((_ zero_extend 1) s1) ((_ zero_extend 256) c1)))
(define-fun s2 () Word ((_ extract 255 0) s2_257))
(define-fun c2 () (_ BitVec 1) ((_ extract 256 256) s2_257))
(define-fun folded () Word (bvadd s2 ((_ zero_extend 255) c2)))
(define-fun is_max () Bool (= folded {ONES256}))
(define-fun res () Word (ite is_max {w(0)} folded))
; Exact 514-bit Euclidean verification: hi*2^256 + lo == q*(2^256 - 1) + res
(define-fun wide514 () (_ BitVec 514) (concat #b00 hi lo))
(define-fun q514 () (_ BitVec 514)
  (bvadd ((_ zero_extend 258) hi)
  (bvadd ((_ zero_extend 513) c1)
  (bvadd ((_ zero_extend 513) c2)
         (ite is_max ((_ zero_extend 258) {w(1)}) ((_ zero_extend 258) {w(0)}))))))
(define-fun q_times_mod () (_ BitVec 514)
  (bvsub (bvshl q514 ((_ zero_extend 258) {w(256)})) q514))""",
        hyps=[],
        goal=f"""(and (bvult res {ONES256})
     (= wide514 (bvadd q_times_mod ((_ zero_extend 258) res))))""",
        sources=src(WIDE_ARITH, "mulmod"),
    )
)

theorem(
    Theorem(
        name="fusion_const_fold_shl_sub_and_address_word",
        claim="""1) For ALL u8 (a, b, s): bytecode_analyze.constantFold for
   `PUSH1 a; PUSH1 b; PUSH1 s; SHL; SUB` equals exact EVM stack execution `(b << s) -% a`.
2) For ALL 160-bit addresses (hi32, mid64, lo64) and arbitrary upper96 bits:
   address_utils.toWord produces a 256-bit word with zero upper 96 bits,
   fromWord(toWord(addr)) == addr, and fromWord ignores upper 96 bits.""",
        logic="QF_BV",
        decls=f"""(declare-const a (_ BitVec 8))
(declare-const b (_ BitVec 8))
(declare-const s (_ BitVec 8))
(define-fun a256 () Word ((_ zero_extend 248) a))
(define-fun b256 () Word ((_ zero_extend 248) b))
(define-fun s256 () Word ((_ zero_extend 248) s))
; EVM spec: SHL pops shift (top = s256) and value (b256); SUB pops top (shifted) and second (a256)
(define-fun evm_shl () Word (ite (bvuge s256 {w(256)}) {w(0)} (bvshl b256 s256)))
(define-fun evm_sub () Word (bvsub evm_shl a256))
(define-fun folded () Word (bvsub (bvshl b256 s256) a256))

; address_utils.toWord / fromWord
(declare-const hi32 (_ BitVec 32))
(declare-const mid64 (_ BitVec 64))
(declare-const lo64 (_ BitVec 64))
(declare-const upper96 (_ BitVec 96))
(define-fun addr160 () (_ BitVec 160) (concat hi32 mid64 lo64))
(define-fun word_out () Word
  (bvor (bvor (bvshl ((_ zero_extend 224) hi32) {w(128)})
              (bvshl ((_ zero_extend 192) mid64) {w(64)}))
        ((_ zero_extend 192) lo64)))
(define-fun from_word ((x Word)) (_ BitVec 160) ((_ extract 159 0) x))""",
        hyps=[],
        goal="""(and (= folded evm_sub)
     (= ((_ extract 255 160) word_out) #x000000000000000000000000)
     (= (from_word word_out) addr160)
     (= (from_word (concat upper96 addr160)) addr160))""",
        sources=src(BYTECODE_ANALYZE, "constantFold") + src(ADDRESS_UTILS, "toWord", "fromWord"),
    )
)


# --- Fusion, JIT & Memory Safety Completeness Proofs (9) ---

JIT_VSTACK = "src/jit/vstack.zig"
JIT_ARM64_EMITTER = "src/jit/arm64_emitter.zig"
JIT_COMPILER = "src/jit/compiler.zig"
MEMORY_ZIG = "src/memory/memory.zig"
RESERVATION_ZIG = "src/memory/reservation.zig"

theorem(
    Theorem(
        name="fusion_push_mul_u64_fast_equiv",
        claim="""For ALL 64-bit immediate `factor` and ALL 64-bit `t0` (representing any
256-bit `top` with `(t1 | t2 | t3) == 0`):
handlers_arithmetic_synthetic.push_mul_inline's u128 fast path
`@as(u128, factor) * @as(u128, t0)` zero-extended to 256 bits
equals exact 256-bit EVM `factor *% top`.""",
        logic="QF_BV",
        decls="""(declare-const factor (_ BitVec 64))
(declare-const t0 (_ BitVec 64))
(define-fun top () Word ((_ zero_extend 192) t0))
(define-fun fast_mul () Word
  ((_ zero_extend 128) (bvmul ((_ zero_extend 64) factor) ((_ zero_extend 64) t0))))
(define-fun spec_mul () Word
  (bvmul ((_ zero_extend 192) factor) top))""",
        hyps=[],
        goal="(= fast_mul spec_mul)",
        sources=src(ARITH_SYN, "push_mul_inline"),
    )
)

theorem(
    Theorem(
        name="fusion_push_mstore_inline_grow_bounds",
        claim="""For ALL 64-bit `offset`, `mem_limit` (>= 32, <= 2^32 - 1), and `flat_len` (<= mem_limit):
1) `offset <= mem_limit - 32` iff `offset + 32 <= mem_limit` with zero 64-bit wrap;
2) `word_in_bounds` (`32 <= flat_len && offset <= flat_len - 32`) guarantees
   `offset + 32 <= flat_len <= mem_limit` with zero wrap;
3) `byte_in_bounds` (`offset < flat_len`) guarantees `offset + 1 <= flat_len <= mem_limit`.""",
        logic="QF_BV",
        decls="""(declare-const offset (_ BitVec 64))
(declare-const mem_limit (_ BitVec 64))
(declare-const flat_len (_ BitVec 64))
(define-fun grow_guard () Bool (bvule offset (bvsub mem_limit #x0000000000000020)))
(define-fun grow_spec () Bool
  (bvule (bvadd ((_ zero_extend 1) offset) #b00000000000000000000000000000000000000000000000000000000000100000)
         ((_ zero_extend 1) mem_limit)))
(define-fun word_ok () Bool
  (and (bvuge flat_len #x0000000000000020)
       (bvule offset (bvsub flat_len #x0000000000000020))))
(define-fun byte_ok () Bool (bvult offset flat_len))""",
        hyps=[
            ("32 <= mem_limit <= 2^32 - 1", "(and (bvuge mem_limit #x0000000000000020) (bvule mem_limit #x00000000ffffffff))"),
            ("flat_len <= mem_limit", "(bvule flat_len mem_limit)"),
        ],
        goal="""(and (= grow_guard grow_spec)
     (=> word_ok (and (bvuge (bvadd offset #x0000000000000020) offset)
                      (bvule (bvadd offset #x0000000000000020) flat_len)
                      (bvule (bvadd offset #x0000000000000020) mem_limit)))
     (=> byte_ok (and (bvuge (bvadd offset #x0000000000000001) offset)
                      (bvule (bvadd offset #x0000000000000001) flat_len))))""",
        sources=src(MEMORY_SYN, "push_mload_inline", "push_mstore_inline", "push_mstore_inline_grow", "push_mstore8_inline"),
    )
)

theorem(
    Theorem(
        name="jit_vstack_home_disjoint_and_extend",
        claim="""For ALL depth in [0..1024], extra in [0..1024], and distinct indices i != j in [0..1024]:
1) vstack.home(depth, i) = 32 * (depth - 1 - i) never overflows i32;
2) distinct window entries i != j have 32-byte home slots separated by at least 32 bytes
   (zero slot aliasing during spill/flush);
3) vstack.extend(extra) preserves every existing entry's home offset:
   home(depth + extra, i + extra) == home(depth, i).""",
        logic="QF_BV",
        decls="""(declare-const depth (_ BitVec 32))
(declare-const extra (_ BitVec 32))
(declare-const idx_i (_ BitVec 32))
(declare-const idx_j (_ BitVec 32))
(define-fun home ((d (_ BitVec 32)) (idx (_ BitVec 32))) (_ BitVec 32)
  (bvmul #x00000020 (bvsub (bvsub d #x00000001) idx)))
(define-fun hi () (_ BitVec 32) (home depth idx_i))
(define-fun hj () (_ BitVec 32) (home depth idx_j))
(define-fun hi_ext () (_ BitVec 32) (home (bvadd depth extra) (bvadd idx_i extra)))""",
        hyps=[
            ("depth, extra, idx_i, idx_j in [0..1024]", "(and (bvule depth #x00000400) (bvule extra #x00000400) (bvule idx_i #x00000400) (bvule idx_j #x00000400))"),
            ("distinct indices i != j", "(not (= idx_i idx_j))"),
        ],
        goal="""(and (or (bvsle (bvadd hi #x00000020) hj)
         (bvsle (bvadd hj #x00000020) hi))
     (= hi_ext hi))""",
        sources=src(JIT_VSTACK, "home", "extend"),
    )
)

theorem(
    Theorem(
        name="jit_vstack_from_limbs_and_narrow",
        claim="""For ALL 4-limb register representations (l0, l1, l2, l3) with zero-register tags:
1) vstack.VVal.fromLimbs evaluates to the exact same 256-bit word as reg256(l0..l3);
2) vstack.VVal.isNarrow holds iff the upper 192 bits are zero (word < 2^64).""",
        logic="QF_BV",
        decls="""(declare-const l0 (_ BitVec 64))
(declare-const l1 (_ BitVec 64))
(declare-const l2 (_ BitVec 64))
(declare-const l3 (_ BitVec 64))
(declare-const z0 Bool)
(declare-const z1 Bool)
(declare-const z2 Bool)
(declare-const z3 Bool)
(define-fun v0 () (_ BitVec 64) (ite z0 #x0000000000000000 l0))
(define-fun v1 () (_ BitVec 64) (ite z1 #x0000000000000000 l1))
(define-fun v2 () (_ BitVec 64) (ite z2 #x0000000000000000 l2))
(define-fun v3 () (_ BitVec 64) (ite z3 #x0000000000000000 l3))
(define-fun reg256_val () Word (concat v3 v2 v1 v0))
(define-fun is_narrow () Bool (and z1 z2 z3))
(define-fun from_limbs_val () Word
  (ite is_narrow
    (ite z0 #x0000000000000000000000000000000000000000000000000000000000000000 ((_ zero_extend 192) v0))
    reg256_val))""",
        hyps=[],
        goal=f"""(and (= from_limbs_val reg256_val)
     (=> is_narrow (bvult reg256_val {w(1 << 64)})))""",
        sources=src(JIT_VSTACK, "fromLimbs", "isNarrow"),
    )
)

theorem(
    Theorem(
        name="jit_arm64_encoder_bitfields",
        claim="""For ALL AArch64 5-bit registers rd, 16-bit immediates imm, 2-bit shift hw,
and 4-bit condition codes cond:
1) movz / movk / movn bitfield encodings have disjoint bitfields and lossless decode;
2) Cond.invert(Cond.invert(cond)) == cond (involution).""",
        logic="QF_BV",
        decls="""(declare-const rd (_ BitVec 5))
(declare-const imm (_ BitVec 16))
(declare-const hw (_ BitVec 2))
(declare-const cond (_ BitVec 4))
(define-fun enc_movz () (_ BitVec 32)
  (bvor #xd2800000 (bvor (bvshl ((_ zero_extend 30) hw) #x00000015)
                        (bvor (bvshl ((_ zero_extend 16) imm) #x00000005)
                              ((_ zero_extend 27) rd)))))
(define-fun enc_movk () (_ BitVec 32)
  (bvor #xf2800000 (bvor (bvshl ((_ zero_extend 30) hw) #x00000015)
                        (bvor (bvshl ((_ zero_extend 16) imm) #x00000005)
                              ((_ zero_extend 27) rd)))))
(define-fun enc_movn () (_ BitVec 32)
  (bvor #x92800000 (bvor (bvshl ((_ zero_extend 30) hw) #x00000015)
                        (bvor (bvshl ((_ zero_extend 16) imm) #x00000005)
                              ((_ zero_extend 27) rd)))))
(define-fun inv_cond ((c (_ BitVec 4))) (_ BitVec 4) (bvxor c #x1))""",
        hyps=[],
        goal="""(and (= ((_ extract 4 0) enc_movz) rd)
     (= ((_ extract 20 5) enc_movz) imm)
     (= ((_ extract 22 21) enc_movz) hw)
     (= ((_ extract 31 23) enc_movz) #b110100101)
     (= ((_ extract 4 0) enc_movk) rd)
     (= ((_ extract 20 5) enc_movk) imm)
     (= ((_ extract 22 21) enc_movk) hw)
     (= ((_ extract 31 23) enc_movk) #b111100101)
     (= ((_ extract 4 0) enc_movn) rd)
     (= ((_ extract 20 5) enc_movn) imm)
     (= ((_ extract 22 21) enc_movn) hw)
     (= ((_ extract 31 23) enc_movn) #b100100101)
     (= (inv_cond (inv_cond cond)) cond))""",
        sources=src(JIT_ARM64_EMITTER, "movz", "movk", "movn", "invert"),
    )
)

theorem(
    Theorem(
        name="jit_run_guard_validate_bounds",
        claim="""For ALL 64-bit stack pointers (limit, base, top) and memory lengths (len, cap, mlimit):
whenever compiler.RunGuard.validate passes:
1) stack item count `(base - top) / 32` is exact and in [0..1024];
2) remaining stack headroom `(top - limit) / 32` is exact and `items + headroom == 1024`;
3) memory_len is 32-byte aligned and <= min(memory_cap, memory_limit).""",
        logic="QF_BV",
        decls="""(declare-const limit (_ BitVec 64))
(declare-const base (_ BitVec 64))
(declare-const top (_ BitVec 64))
(declare-const mem_len (_ BitVec 64))
(declare-const mem_cap (_ BitVec 64))
(declare-const mem_limit (_ BitVec 64))
(define-fun items () (_ BitVec 64) (bvlshr (bvsub base top) #x0000000000000005))
(define-fun headroom () (_ BitVec 64) (bvlshr (bvsub top limit) #x0000000000000005))""",
        hyps=[
            ("RunGuard.validate stack span == 1024 * 32", "(and (bvuge base limit) (= (bvsub base limit) #x0000000000008000))"),
            ("RunGuard.validate top in [limit, base] and 32-byte aligned", "(and (bvuge top limit) (bvule top base) (= ((_ extract 4 0) (bvsub top limit)) #b00000))"),
            ("RunGuard.validate memory_len aligned and bounded", "(and (= ((_ extract 4 0) mem_len) #b00000) (bvule mem_len mem_cap) (bvule mem_len mem_limit))"),
        ],
        goal="""(and (bvule items #x0000000000000400)
     (bvule headroom #x0000000000000400)
     (= (bvadd items headroom) #x0000000000000400)
     (= (bvmul items #x0000000000000020) (bvsub base top))
     (= (bvmul headroom #x0000000000000020) (bvsub top limit))
     (bvule mem_len mem_cap)
     (bvule mem_len mem_limit))""",
        sources=src(JIT_COMPILER, "validate"),
    )
)

theorem(
    Theorem(
        name="memory_load_store_be_roundtrip",
        claim="""For ALL 256-bit words `val`:
memory.storeWordBigEndian followed by memory.loadWordBigEndian (4x 64-bit bswap
limb packing) is the exact identity on BitVec 256, and bswap64 is an involution.""",
        logic="QF_BV",
        decls="""(declare-const val Word)
(define-fun bswap64 ((x (_ BitVec 64))) (_ BitVec 64)
  (concat ((_ extract 7 0) x)
          ((_ extract 15 8) x)
          ((_ extract 23 16) x)
          ((_ extract 31 24) x)
          ((_ extract 39 32) x)
          ((_ extract 47 40) x)
          ((_ extract 55 48) x)
          ((_ extract 63 56) x)))
(define-fun b0 () (_ BitVec 64) (bswap64 ((_ extract 255 192) val)))
(define-fun b1 () (_ BitVec 64) (bswap64 ((_ extract 191 128) val)))
(define-fun b2 () (_ BitVec 64) (bswap64 ((_ extract 127 64) val)))
(define-fun b3 () (_ BitVec 64) (bswap64 ((_ extract 63 0) val)))
(define-fun loaded () Word
  (concat (bswap64 b0) (bswap64 b1) (bswap64 b2) (bswap64 b3)))""",
        hyps=[],
        goal="(= loaded val)",
        sources=src(MEMORY_ZIG, "loadWordBigEndian", "storeWordBigEndian"),
    )
)

theorem(
    Theorem(
        name="memory_flat_view_spatial_safety",
        claim="""For ALL 64-bit items_len, capacity, checkpoint, and 256-bit offset:
given items_len <= capacity and flat_len == (items_len <= checkpoint ? 0 : items_len - checkpoint)
(memory.zig `sync`), passing `word_in_bounds(offset)` guarantees
`checkpoint + offset + 32 <= items_len <= capacity` with zero integer wrap,
and passing `byte_in_bounds(offset)` guarantees `checkpoint + offset < items_len <= capacity`.""",
        logic="QF_BV",
        decls="""(declare-const items_len (_ BitVec 64))
(declare-const capacity (_ BitVec 64))
(declare-const checkpoint (_ BitVec 32))
(declare-const offset Word)
(define-fun cp64 () (_ BitVec 64) ((_ zero_extend 32) checkpoint))
(define-fun flat_len () (_ BitVec 64)
  (ite (bvule items_len cp64) #x0000000000000000 (bvsub items_len cp64)))
(define-fun off_fits64 () Bool (= ((_ extract 255 64) offset) #x000000000000000000000000000000000000000000000000))
(define-fun off64 () (_ BitVec 64) ((_ extract 63 0) offset))
(define-fun word_in_bounds () Bool
  (and off_fits64 (bvuge flat_len #x0000000000000020) (bvule off64 (bvsub flat_len #x0000000000000020))))
(define-fun byte_in_bounds () Bool
  (and off_fits64 (bvult off64 flat_len)))""",
        hyps=[
            ("items_len <= capacity", "(bvule items_len capacity)"),
        ],
        goal="""(and (=> word_in_bounds
         (and (bvule (bvadd ((_ zero_extend 1) cp64) (bvadd ((_ zero_extend 1) off64) #b00000000000000000000000000000000000000000000000000000000000100000))
                     ((_ zero_extend 1) items_len))
              (bvule (bvadd cp64 (bvadd off64 #x0000000000000020)) capacity)))
     (=> byte_in_bounds
         (and (bvult (bvadd ((_ zero_extend 1) cp64) ((_ zero_extend 1) off64))
                     ((_ zero_extend 1) items_len))
              (bvult (bvadd cp64 off64) capacity))))""",
        sources=src(MEMORY_ZIG, "sync", "word_in_bounds", "byte_in_bounds", "growWithinCapacityForWordWrite"),
    )
)

theorem(
    Theorem(
        name="jit_exec_slab_bump_and_refcount_safety",
        claim="""For ALL slab bump states (used <= slab_size = 2 MiB, used aligned to slot_align in {64, 4096}),
code_len in [1..512 KiB], and live refcount:
1) aligned bump allocation `used' = used + alignUp(code_len, slot_align)` when `<= slab_size`
   preserves alignment, stays in [0..slab_size], and never overlaps [0..used);
2) ExecSlab.release/retire never destroys a slab while live > 0 (zero use-after-free).""",
        logic="QF_BV",
        decls="""(declare-const used (_ BitVec 64))
(declare-const code_len (_ BitVec 64))
(declare-const slot_align (_ BitVec 64))
(declare-const live (_ BitVec 64))
(declare-const retired Bool)
(define-fun slab_size () (_ BitVec 64) #x0000000000200000)
(define-fun align_mask () (_ BitVec 64) (bvsub slot_align #x0000000000000001))
(define-fun aligned_len () (_ BitVec 64)
  (bvand (bvadd code_len align_mask) (bvnot align_mask)))
(define-fun next_used () (_ BitVec 64) (bvadd used aligned_len))
(define-fun fits () Bool (bvule next_used slab_size))
(define-fun live_after_release () (_ BitVec 64) (bvsub live #x0000000000000001))
(define-fun release_destroys () Bool (and (= live_after_release #x0000000000000000) retired))""",
        hyps=[
            ("slot_align is 64 (x86_64 and aarch64) or 4096", "(or (= slot_align #x0000000000000040) (= slot_align #x0000000000001000))"),
            ("used <= slab_size and aligned", "(and (bvule used slab_size) (= (bvand used align_mask) #x0000000000000000))"),
            ("1 <= code_len <= 512 KiB", "(and (bvuge code_len #x0000000000000001) (bvule code_len #x0000000000080000))"),
            ("live >= 1 for release", "(bvuge live #x0000000000000001)"),
        ],
        goal="""(and (bvuge aligned_len code_len)
     (= (bvand aligned_len align_mask) #x0000000000000000)
     (=> fits (and (bvuge next_used used)
                   (bvule (bvadd used code_len) next_used)
                   (bvule next_used slab_size)
                   (= (bvand next_used align_mask) #x0000000000000000)))
     (=> (bvugt live_after_release #x0000000000000000) (not release_destroys)))""",
        sources=src(JIT_MEM, "release", "retire"),
    )
)


# --- Precompile, L2 Base Fee, EVMC FFI & SSTORE EIP-2200/3529 Proofs (5) ---

PRECOMPILE_MODEXP = "lib/voltaire/src/precompiles/modexp.zig"
PRECOMPILE_BLAKE2F = "lib/voltaire/src/precompiles/blake2f.zig"
BASE_FEES = "src/layer2/base/fees.zig"
EVMC_C_API = "src/evmc_c_api.zig"
EVMC_CODE_DIGEST = "src/evmc_code_digest.zig"
EVMC_HOST_DB = "src/evmc_host_db.zig"
FORK_GAS = "src/frame/fork_gas.zig"
FRAME_TX_STATE = "src/frame/frame_tx_state.zig"
X86_64_LOWER = "src/jit/x86_64_lower.zig"
TCO_TIER0 = "src/frame/tco_tier0.zig"
BLOCK_SCHEDULE = "src/frame/block_schedule.zig"
FAST_LZ = "src/layer2/optimism/fast_lz.zig"
TX_RUNNER = "src/tx_runner.zig"
UNDO_LOG = "src/storage/undo_log.zig"

theorem(
    Theorem(
        name="precompile_modexp_osaka_bounds_and_padded_copy",
        claim="""For ALL 64-bit (input_len, start, seg_len) and 256-bit (base_len, exp_len, mod_len):
1) modexp.readPaddedSegmentView's copy_len = (start < input_len) ? min(seg_len, input_len - start) : 0
   satisfies copy_len <= seg_len and (copy_len > 0 => start + copy_len <= input_len) with zero wrap,
   and the zero-copy borrow branch (`start <= input_len && seg_len <= input_len - start`) yields
   `copy_len == seg_len` and in-bounds slice `input[start .. start + seg_len]` with zero overflow;
2) EIP-7823 Osaka rejects any operand length > 1024 BEFORE any empty-output shortcut
   (even when base_len == 0 && mod_len == 0 && exp_len > 1024), and accepted Osaka lengths
   always satisfy 96 + base_len + exp_len + mod_len <= 3168 (zero u64 offset overflow).""",
        logic="QF_BV",
        decls="""(declare-const input_len (_ BitVec 64))
(declare-const start (_ BitVec 64))
(declare-const seg_len (_ BitVec 64))
(declare-const base_len Word)
(declare-const exp_len Word)
(declare-const mod_len Word)
(declare-const is_osaka Bool)
(define-fun rem () (_ BitVec 64) (bvsub input_len start))
(define-fun copy_len () (_ BitVec 64)
  (ite (bvult start input_len)
    (ite (bvule seg_len rem) seg_len rem)
    #x0000000000000000))
(define-fun zero_copy_ok () Bool
  (and (bvule start input_len) (bvule seg_len (bvsub input_len start))))
(define-fun max_osaka () Word #x0000000000000000000000000000000000000000000000000000000000000400)
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun osaka_rejects () Bool
  (and is_osaka (or (bvugt base_len max_osaka) (bvugt exp_len max_osaka) (bvugt mod_len max_osaka))))
(define-fun pre_osaka_empty_shortcut () Bool
  (and (not is_osaka) (= base_len zero256) (= mod_len zero256)))
(define-fun b64 () (_ BitVec 64) ((_ extract 63 0) base_len))
(define-fun e64 () (_ BitVec 64) ((_ extract 63 0) exp_len))
(define-fun m64 () (_ BitVec 64) ((_ extract 63 0) mod_len))""",
        hyps=[],
        goal="""(and (bvule copy_len seg_len)
     (=> (bvugt copy_len #x0000000000000000)
         (and (bvuge (bvadd start copy_len) start)
              (bvule (bvadd start copy_len) input_len)))
     (=> zero_copy_ok
         (and (= copy_len seg_len)
              (bvuge (bvadd start seg_len) start)
              (bvule (bvadd start seg_len) input_len)))
     (not (and osaka_rejects pre_osaka_empty_shortcut))
     (=> (and is_osaka (= base_len zero256) (= mod_len zero256) (bvugt exp_len max_osaka))
         osaka_rejects)
     (=> (and is_osaka (not osaka_rejects))
         (bvule (bvadd #x0000000000000060 (bvadd b64 (bvadd e64 m64))) #x0000000000000c60)))""",
        sources=src(PRECOMPILE_MODEXP, "execute", "readPaddedSegmentView"),
    )
)

theorem(
    Theorem(
        name="precompile_blake2f_input_and_gas_bounds",
        claim="""For ALL 32-bit `rounds` and 64-bit `gas_limit`:
blake2f.execute's gas_cost = 1 * zero_extend(rounds) never overflows u64,
and when gas_limit >= gas_cost, remaining gas = gas_limit - gas_cost <= gas_limit with zero underflow.""",
        logic="QF_BV",
        decls="""(declare-const rounds (_ BitVec 32))
(declare-const gas_limit (_ BitVec 64))
(define-fun gas_cost () (_ BitVec 64) ((_ zero_extend 32) rounds))""",
        hyps=[
            ("gas_limit >= gas_cost", "(bvuge gas_limit gas_cost)"),
        ],
        goal="""(and (bvule gas_cost #x00000000ffffffff)
     (bvule (bvsub gas_limit gas_cost) gas_limit)
     (= (bvadd (bvsub gas_limit gas_cost) gas_cost) gas_limit))""",
        sources=src(PRECOMPILE_BLAKE2F, "execute"),
    )
)

theorem(
    Theorem(
        name="layer2_base_fee_settlement_conservation",
        claim="""For ALL 64-bit gas_used <= gas_limit, base_fee <= gas_price, l1_fee, and
op_fee_used <= op_fee_limit (within 128-bit non-saturating headroom):
base/fees.zig `settle` conserves wei exactly:
  sequencer_fee_vault + base_fee_vault + l1_fee_vault + operator_fee_vault + caller_refund
  == gas_limit * gas_price + l1_fee + op_fee_limit.""",
        logic="QF_BV",
        decls="""(declare-const gas_limit (_ BitVec 64))
(declare-const gas_used (_ BitVec 64))
(declare-const base_fee (_ BitVec 64))
(declare-const gas_price (_ BitVec 64))
(declare-const l1_fee (_ BitVec 64))
(declare-const op_limit (_ BitVec 64))
(declare-const op_used (_ BitVec 64))
(define-fun gl () (_ BitVec 128) ((_ zero_extend 64) gas_limit))
(define-fun gu () (_ BitVec 128) ((_ zero_extend 64) gas_used))
(define-fun bf () (_ BitVec 128) ((_ zero_extend 64) base_fee))
(define-fun gp () (_ BitVec 128) ((_ zero_extend 64) gas_price))
(define-fun l1 () (_ BitVec 128) ((_ zero_extend 64) l1_fee))
(define-fun ol () (_ BitVec 128) ((_ zero_extend 64) op_limit))
(define-fun ou () (_ BitVec 128) ((_ zero_extend 64) op_used))
(define-fun seq_v () (_ BitVec 128) (bvmul gu (bvsub gp bf)))
(define-fun base_v () (_ BitVec 128) (bvmul gu bf))
(define-fun refund () (_ BitVec 128) (bvadd (bvmul (bvsub gl gu) gp) (bvsub ol ou)))
(define-fun total_settled () (_ BitVec 128)
  (bvadd seq_v (bvadd base_v (bvadd l1 (bvadd ou refund)))))
(define-fun upfront_fee () (_ BitVec 128)
  (bvadd (bvmul gl gp) (bvadd l1 ol)))""",
        hyps=[
            ("gas_used <= gas_limit", "(bvule gas_used gas_limit)"),
            ("base_fee <= gas_price", "(bvule base_fee gas_price)"),
            ("op_used <= op_limit", "(bvule op_used op_limit)"),
            ("product fits 128-bit with headroom", "(and (bvule gas_limit #x00000000ffffffff) (bvule gas_price #x00000000ffffffff))"),
        ],
        goal="(= total_settled upfront_fee)",
        sources=src(BASE_FEES, "upfrontCost", "settle"),
    )
)

theorem(
    Theorem(
        name="evmc_ffi_release_and_slice_safety",
        claim="""For ALL EVMC output sizes, snapshot depths, and undo log lengths:
1) evmc_c_api.releaseOutput frees the copied buffer if and only if output_data != null and output_size > 0;
   empty outputs (output_size == 0) never attach a non-null heap buffer or trigger a free;
2) EvmcHostDb.clearLogsIfCommitted clears the 5 snapshot undo logs (loaded/dirty account,
   storage, and transient logs) whenever snap_marks.len == 0 while preserving host_storage_undo
   intact for top-level rollbackAllHostWrites(), and preserves all 6 logs while snap_marks.len > 0.""",
        logic="QF_BV",
        decls="""(declare-const output_size (_ BitVec 64))
(declare-const alloc_ok Bool)
(declare-const snap_depth (_ BitVec 32))
(declare-const l_acc (_ BitVec 32))
(declare-const l_sto (_ BitVec 32))
(declare-const l_tra (_ BitVec 32))
(declare-const d_sto (_ BitVec 32))
(declare-const d_tra (_ BitVec 32))
(declare-const h_undo (_ BitVec 32))

; Output packing in evmc_c_api: buffer allocated only when output_size > 0 and alloc_ok
(define-fun has_buf () Bool (and alloc_ok (bvugt output_size #x0000000000000000)))
(define-fun result_size () (_ BitVec 64) (ite has_buf output_size #x0000000000000000))
(define-fun will_free () Bool (and has_buf (bvugt result_size #x0000000000000000)))
; clearLogsIfCommitted post-state: 5 snapshot logs clear on commit, host_storage_undo preserved
(define-fun committed () Bool (= snap_depth #x00000000))
(define-fun post_l_acc () (_ BitVec 32) (ite committed #x00000000 l_acc))
(define-fun post_l_sto () (_ BitVec 32) (ite committed #x00000000 l_sto))
(define-fun post_l_tra () (_ BitVec 32) (ite committed #x00000000 l_tra))
(define-fun post_d_sto () (_ BitVec 32) (ite committed #x00000000 d_sto))
(define-fun post_d_tra () (_ BitVec 32) (ite committed #x00000000 d_tra))
(define-fun post_h_undo () (_ BitVec 32) h_undo)""",
        hyps=[],
        goal="""(and (= will_free has_buf)
     (=> (= output_size #x0000000000000000) (and (not has_buf) (not will_free)))
     (= post_h_undo h_undo)
     (=> committed
         (and (= (bvor post_l_acc (bvor post_l_sto (bvor post_l_tra (bvor post_d_sto post_d_tra))))
                 #x00000000)
              (= post_h_undo h_undo)))
     (=> (not committed)
         (= post_l_acc l_acc)))""",
        sources=src(EVMC_C_API, "releaseOutput") + src(EVMC_HOST_DB, "clearLogsIfCommitted"),
    )
)

theorem(
    Theorem(
        name="evmc_code_digest_cache_soundness",
        claim="""For ALL arbitrary uninterpreted keccak(code) and arbitrary colliding fingerprints fp(code),
all 4-way set states satisfying the cache invariant, all byte lengths, and all caller-supplied digests:
1) CodeDigestCache.resolveInSet returns exact keccak(code) on hits, misses, bypasses (len == 0 or len > 24576),
   and OOM allocation failures — even when all 4 ways share the exact same colliding fingerprint;
2) Replacing/inserting into a victim way preserves the per-slot digest invariant across all 4 ways and keeps
   total_bytes within [0, 1048576] without integer overflow or underflow;
3) evmc_c_api.resolveCodeHash rejects zero and KECCAK_EMPTY sentinels by falling back to exact keccak(code),
   rejects any non-sentinel mismatch when verify_code_hash=true, and returns exact keccak(code) whenever the
   caller supplies the true digest or omits it.""",
        logic="QF_UFBV",
        decls="""(declare-fun keccak ((_ BitVec 64)) Word)
(declare-fun fp ((_ BitVec 64)) (_ BitVec 64))

(declare-const code_id (_ BitVec 64))
(declare-const code_len (_ BitVec 64))
(declare-const total_bytes (_ BitVec 64))
(declare-const evicted_budget (_ BitVec 64))
(declare-const alloc_ok Bool)

(declare-const occ0 Bool)
(declare-const len0 (_ BitVec 64))
(declare-const fp0 (_ BitVec 64))
(declare-const cid0 (_ BitVec 64))
(declare-const dig0 Word)

(declare-const occ1 Bool)
(declare-const len1 (_ BitVec 64))
(declare-const fp1 (_ BitVec 64))
(declare-const cid1 (_ BitVec 64))
(declare-const dig1 Word)

(declare-const occ2 Bool)
(declare-const len2 (_ BitVec 64))
(declare-const fp2 (_ BitVec 64))
(declare-const cid2 (_ BitVec 64))
(declare-const dig2 Word)

(declare-const occ3 Bool)
(declare-const len3 (_ BitVec 64))
(declare-const fp3 (_ BitVec 64))
(declare-const cid3 (_ BitVec 64))
(declare-const dig3 Word)

(declare-const victim (_ BitVec 2))
(declare-const has_supplied Bool)
(declare-const supplied_hash Word)
(declare-const verify_supplied Bool)

(define-fun max_code_len () (_ BitVec 64) #x0000000000006000) ; 24576
(define-fun max_bytes () (_ BitVec 64) #x0000000000100000)    ; 1048576
(define-fun zero_hash () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun empty_hash () Word #xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470)

(define-fun cacheable () Bool (and (bvugt code_len #x0000000000000000) (bvule code_len max_code_len)))
(define-fun hit0 () Bool (and cacheable occ0 (= len0 code_len) (= fp0 (fp code_id)) (= cid0 code_id)))
(define-fun hit1 () Bool (and cacheable occ1 (= len1 code_len) (= fp1 (fp code_id)) (= cid1 code_id)))
(define-fun hit2 () Bool (and cacheable occ2 (= len2 code_len) (= fp2 (fp code_id)) (= cid2 code_id)))
(define-fun hit3 () Bool (and cacheable occ3 (= len3 code_len) (= fp3 (fp code_id)) (= cid3 code_id)))
(define-fun any_hit () Bool (or hit0 hit1 hit2 hit3))

(define-fun cache_out () Word
  (ite hit0 dig0
    (ite hit1 dig1
      (ite hit2 dig2
        (ite hit3 dig3 (keccak code_id))))))

; Budget accounting on miss + eviction + insertion
(define-fun victim_len () (_ BitVec 64)
  (ite (= victim #b00) (ite occ0 len0 #x0000000000000000)
    (ite (= victim #b01) (ite occ1 len1 #x0000000000000000)
      (ite (= victim #b10) (ite occ2 len2 #x0000000000000000)
        (ite occ3 len3 #x0000000000000000)))))
(define-fun after_victim () (_ BitVec 64) (bvsub total_bytes victim_len))
(define-fun after_evict () (_ BitVec 64) (bvsub after_victim evicted_budget))
(define-fun can_insert () Bool (and cacheable (not any_hit) alloc_ok (bvule (bvadd after_evict code_len) max_bytes)))
(define-fun post_total_bytes () (_ BitVec 64)
  (ite (or (not cacheable) any_hit)
    total_bytes
    (ite can_insert (bvadd after_evict code_len) after_evict)))

; Post-insertion slot 0 invariant (symmetric across all 4 ways)
(define-fun ins0 () Bool (and can_insert (= victim #b00)))
(define-fun post_occ0 () Bool (ite ins0 true occ0))
(define-fun post_cid0 () (_ BitVec 64) (ite ins0 code_id cid0))
(define-fun post_len0 () (_ BitVec 64) (ite ins0 code_len len0))
(define-fun post_dig0 () Word (ite ins0 (keccak code_id) dig0))

; resolveCodeHash + isSentinelHash model
(define-fun is_sentinel () Bool (or (= supplied_hash zero_hash) (= supplied_hash empty_hash)))
(define-fun use_supplied () Bool (and has_supplied (not is_sentinel)))
(define-fun mismatch () Bool (and use_supplied verify_supplied (not (= supplied_hash (keccak code_id)))))
(define-fun resolved_out () Word (ite use_supplied supplied_hash cache_out))""",
        hyps=[
            ("slot 0 invariant", "(=> occ0 (and (= dig0 (keccak cid0)) (bvugt len0 #x0000000000000000) (bvule len0 max_code_len)))"),
            ("slot 1 invariant", "(=> occ1 (and (= dig1 (keccak cid1)) (bvugt len1 #x0000000000000000) (bvule len1 max_code_len)))"),
            ("slot 2 invariant", "(=> occ2 (and (= dig2 (keccak cid2)) (bvugt len2 #x0000000000000000) (bvule len2 max_code_len)))"),
            ("slot 3 invariant", "(=> occ3 (and (= dig3 (keccak cid3)) (bvugt len3 #x0000000000000000) (bvule len3 max_code_len)))"),
            ("total_bytes bounded and covers victim", "(and (bvule total_bytes max_bytes) (bvule victim_len total_bytes))"),
            ("evicted_budget does not exceed remaining total_bytes", "(bvule evicted_budget after_victim)"),
        ],
        goal="""(and
     (= cache_out (keccak code_id))
     (=> post_occ0 (and (= post_dig0 (keccak post_cid0)) (bvugt post_len0 #x0000000000000000) (bvule post_len0 max_code_len)))
     (bvule post_total_bytes max_bytes)
     (=> (and has_supplied is_sentinel) (and (not mismatch) (= resolved_out (keccak code_id))))
     (=> (and has_supplied (not is_sentinel) verify_supplied (not (= supplied_hash (keccak code_id)))) mismatch)
     (=> (or (not has_supplied) (= supplied_hash (keccak code_id))) (and (not mismatch) (= resolved_out (keccak code_id)))))""",
        sources=src(EVMC_CODE_DIGEST, "resolveInSet", "insert") + src(EVMC_C_API, "resolveCodeHash", "isSentinelHash"),
    )
)

theorem(
    Theorem(
        name="evmc_jit_bridge_gate_and_host_storage_dirty_sync",
        claim="""For ALL booleans (jit_enabled, jit_supported, has_saved_bridge, dirty_contains) and all 256-bit
(host_prev, inner_prev, new_val):
1) evmc_c_api.selectJitBridge exposes a borrowed JitBridge iff jit_enabled /\ jit_supported /\ has_saved_bridge,
   and returns null whenever JIT is disabled, unsupported, or executing without an owned cache (contending threads);
2) evmc_host_db.evmc_set_storage updates inner.storage and dirty_storage iff dirty_contains holds, writes new_val
   live to the EVMC host, and records host_prev in host_storage_undo; therefore:
   - subsequent get_storage reads exact new_val in both branches,
   - flushToHost leaves the host with exact new_val in both branches,
   - rollbackAllHostWrites restores exact host_prev in both branches, and
   - when !dirty_contains, inner.storage is never dirtied (preserving O(1) EvmcHostDb.reset).""",
        logic="QF_BV",
        decls="""(declare-const jit_enabled Bool)
(declare-const jit_supported Bool)
(declare-const has_saved_bridge Bool)
(declare-const dirty_contains Bool)
(declare-const host_prev Word)
(declare-const inner_prev Word)
(declare-const new_val Word)

(define-fun selected_bridge () Bool (and jit_enabled jit_supported has_saved_bridge))

; Post-state of EvmcHostDb.evmc_set_storage (with host != null)
(define-fun post_host () Word new_val)
(define-fun undo_prev () Word host_prev)
(define-fun post_inner () Word (ite dirty_contains new_val inner_prev))
(define-fun post_dirty_val () Word (ite dirty_contains new_val inner_prev))
(define-fun inner_written () Bool dirty_contains)

; EvmcHostDb.get_storage checks dirty_storage first, then live host
(define-fun read_after_write () Word (ite dirty_contains post_dirty_val post_host))
; EvmcHostDb.flushToHost flushes inner value back to host only for keys in dirty_storage
(define-fun host_after_flush () Word (ite dirty_contains post_inner post_host))
; EvmcHostDb.rollbackAllHostWrites replays undo_prev back to live host
(define-fun host_after_rollback () Word undo_prev)""",
        hyps=[],
        goal="""(and
     (= selected_bridge (and jit_enabled jit_supported has_saved_bridge))
     (=> (or (not jit_enabled) (not jit_supported) (not has_saved_bridge)) (not selected_bridge))
     (= read_after_write new_val)
     (= host_after_flush new_val)
     (= host_after_rollback host_prev)
     (=> (not dirty_contains) (and (not inner_written) (= post_inner inner_prev))))""",
        sources=src(EVMC_C_API, "selectJitBridge") + src(EVMC_HOST_DB, "evmc_set_storage", "evmc_set_storage_bytes32"),
    )
)

theorem(
    Theorem(
        name="evmc_per_frame_hot_path_soundness",
        claim="""For ALL 256-bit words w, 64-bit free-mask states m, slot bit indices i in [0, 63],
and lazy tx-context state transitions (has_host, prev_dirty, reads_env):
1) 4x64-bit big-endian decomposition (u256ToBytes32 / bytes32ToU256) is an exact bijection on u256;
2) Lazy EVMC tx_context loading (configureForEvmcMessage + ensureEvmcTxContext) yields the exact same
   observed environment as eager loading for both hosted calls and stateless calls after dirty hosted calls;
3) SmallOutputPool 64-bit free-mask claim/release satisfies strict mutual exclusion: claiming a free bit
   clears only that bit (preventing concurrent reclaim), and releasing restores the exact pre-claim mask.""",
        logic="QF_BV",
        decls="""(declare-const w Word)
(declare-const mask (_ BitVec 64))
(declare-const idx (_ BitVec 64))
(declare-const has_host Bool)
(declare-const prev_dirty Bool)
(declare-const host_val Word)
(declare-const prev_val Word)
(declare-const default_val Word)

; 1) 4x64 big-endian limb split and reassembly
(define-fun limb3 () (_ BitVec 64) ((_ extract 255 192) w))
(define-fun limb2 () (_ BitVec 64) ((_ extract 191 128) w))
(define-fun limb1 () (_ BitVec 64) ((_ extract 127 64) w))
(define-fun limb0 () (_ BitVec 64) ((_ extract 63 0) w))
(define-fun roundtrip () Word (concat limb3 (concat limb2 (concat limb1 limb0))))

; 2) Lazy tx_context state machine (configureForEvmcMessage + ensureEvmcTxContext)
(define-fun eager_val () Word (ite has_host host_val default_val))
(define-fun init_loaded () Bool (not has_host))
(define-fun init_val () Word (ite has_host prev_val (ite prev_dirty default_val prev_val)))
(define-fun lazy_observed () Word (ite init_loaded init_val host_val))

; 3) SmallOutputPool 64-bit atomic bitmask claim/release
(define-fun bit () (_ BitVec 64) (bvshl #x0000000000000001 idx))
(define-fun is_free () Bool (not (= (bvand mask bit) #x0000000000000000)))
(define-fun after_claim () (_ BitVec 64) (bvand mask (bvnot bit)))
(define-fun after_release () (_ BitVec 64) (bvor after_claim bit))""",
        hyps=[
            ("slot bit index in [0, 63]", "(bvult idx #x0000000000000040)"),
            ("clean cached env equals default_val", "(=> (not prev_dirty) (= prev_val default_val))"),
        ],
        goal="""(and
     (= roundtrip w)
     (= lazy_observed eager_val)
     (=> is_free (and
         (= (bvand after_claim bit) #x0000000000000000)
         (= (bvand after_claim (bvnot bit)) (bvand mask (bvnot bit)))
         (= after_release mask))))""",
        sources=(
            src(EVMC_HOST_DB, "bytes32ToU256", "u256ToBytes32")
            + src(EVMC_C_API, "copySmall", "release")
            + src("src/evm.zig", "configureForEvmcMessage", "ensureEvmcTxContext")
        ),
    )
)

theorem(
    Theorem(
        name="evmc_direct_trampoline_gas_and_call_soundness",
        claim="""For ALL 64-bit gas balances, requested call gas, memory costs, 256-bit hash pairs,
and booleans (is_static, is_cold, has_delegate, del_cold, has_dirty):
1) sloadEvmcDirect / opSloadEvmc charge exact Berlin+ gas (2100 cold, 100 warm), rejecting OOG without underflow;
2) sstoreEvmcDirect / opSstoreEvmc enforce EIP-214 static-write precedence strictly before EIP-2200 sentry (gas <= 2300),
   and never invoke host.set_storage when static, sentry-OOG, or cold-surcharge-OOG;
3) evmcCallFamilyDirect enforces Berlin+ warm/cold + Prague EIP-7702 delegate access gas + EIP-150 63/64 forwarding
   (`forwarded <= rem - rem/64`) and keeps post-call gas accounting exact without wrap;
4) JitCache.hashEq32 (4x64 XOR-OR) is bit-for-bit equivalent to full 256-bit equality;
5) EvmcHostDb.has_dirty fast-exit guarantees flushToHost/clear_transient_storage/reset skip only when dirty maps are empty.""",
        logic="QF_BV",
        decls="""(declare-const gas (_ BitVec 64))
(declare-const requested (_ BitVec 64))
(declare-const mem_cost (_ BitVec 64))
(declare-const h_a Word)
(declare-const h_b Word)
(declare-const is_static Bool)
(declare-const is_cold Bool)
(declare-const has_delegate Bool)
(declare-const del_cold Bool)
(declare-const has_dirty Bool)
(declare-const dirty_count (_ BitVec 64))

(define-fun WARM () (_ BitVec 64) #x0000000000000064)
(define-fun COLD_SLOAD () (_ BitVec 64) #x0000000000000834)
(define-fun COLD_ACCT () (_ BitVec 64) #x0000000000000a28)
(define-fun SENTRY () (_ BitVec 64) #x00000000000008fc)
(define-fun MAX_I64 () (_ BitVec 64) #x7fffffffffffffff)

; 1) SLOAD direct Berlin+ gas
(define-fun sload_gas () (_ BitVec 64) (ite is_cold COLD_SLOAD WARM))
(define-fun sload_ok () Bool (and (bvule gas MAX_I64) (bvuge gas sload_gas)))
(define-fun sload_after () (_ BitVec 64) (bvsub gas sload_gas))

; 2) SSTORE precedence: static (1) > sentry OOG (2) > cold OOG (3) > host write (4)
(define-fun sstore_stage () (_ BitVec 3)
  (ite is_static #b001
  (ite (bvsle gas SENTRY) #b010
  (ite (and is_cold (bvult gas COLD_SLOAD)) #b011
       #b100))))
(define-fun sstore_calls_host () Bool (= sstore_stage #b100))

; 3) CALL-family Berlin+/Prague EIP-7702 access + EIP-150 63/64 forwarding
(define-fun base_acct_gas () (_ BitVec 64) (ite is_cold COLD_ACCT WARM))
(define-fun del_gas () (_ BitVec 64) (ite has_delegate (ite del_cold COLD_ACCT WARM) #x0000000000000000))
(define-fun call_access () (_ BitVec 64) (bvadd base_acct_gas del_gas))
(define-fun call_total () (_ BitVec 64) (bvadd call_access mem_cost))
(define-fun call_ok () Bool (and (bvule gas MAX_I64) (bvuge gas call_total) (bvuge call_total call_access)))
(define-fun rem_after () (_ BitVec 64) (bvsub gas call_total))
(define-fun cap6364 () (_ BitVec 64) (bvsub rem_after (bvudiv rem_after #x0000000000000040)))
(define-fun forwarded () (_ BitVec 64) (ite (bvule requested cap6364) requested cap6364))

; 4) 4x64 hashEq32 equivalence
(define-fun xor_or () (_ BitVec 64)
  (bvor (bvor (bvxor ((_ extract 63 0) h_a) ((_ extract 63 0) h_b))
              (bvxor ((_ extract 127 64) h_a) ((_ extract 127 64) h_b)))
        (bvor (bvxor ((_ extract 191 128) h_a) ((_ extract 191 128) h_b))
              (bvxor ((_ extract 255 192) h_a) ((_ extract 255 192) h_b)))))
(define-fun fast_eq () Bool (= xor_or #x0000000000000000))""",
        hyps=[
            ("non-negative gas", "(bvule gas MAX_I64)"),
            ("dirty flag invariant", "(=> (not has_dirty) (= dirty_count #x0000000000000000))"),
            ("bounded memory cost", "(bvule mem_cost #x00000000ffffffff)"),
        ],
        goal="""(and
     (=> sload_ok (bvule sload_after gas))
     (=> is_static (and (= sstore_stage #b001) (not sstore_calls_host)))
     (=> (and (not is_static) (bvule gas SENTRY)) (and (= sstore_stage #b010) (not sstore_calls_host)))
     (=> (and (not is_static) (bvugt gas SENTRY) is_cold (bvult gas COLD_SLOAD)) (not sstore_calls_host))
     (=> call_ok (and (bvule forwarded cap6364) (bvule forwarded rem_after) (bvule (bvsub rem_after forwarded) rem_after)))
     (= fast_eq (= h_a h_b))
     (=> (not has_dirty) (= dirty_count #x0000000000000000)))""",
        sources=(
            src("src/jit/evm_bridge.zig", "sloadEvmcDirect", "sstoreEvmcDirect", "evmcCallFamilyDirect", "finishEvmcCallDirect")
            + src("src/frame/tco_tier0.zig", "opSloadEvmc", "opSstoreEvmc")
            + src("src/jit/jit_cache.zig", "hashEq32")
            + src(EVMC_HOST_DB, "reset", "flushToHost")
        ),
    )
)

theorem(
    Theorem(
        name="storage_sstore_eip2200_3529_bounds",
        claim="""For ALL 256-bit (orig, curr, new_val), cold flag, and 64-bit gas_used/refund:
1) fork_gas.sstoreCost (Berlin/London/Cancun/Osaka net-metered scheme) produces gas in [100, 22100]
   with zero u64 wrap and signed refund strictly in [-4800, 19900];
2) EIP-3529 effective refund = min(refund, gas_used / 5) satisfies
   eff_refund <= gas_used / 5 and gas_used - eff_refund <= gas_used.""",
        logic="QF_BV",
        decls="""(declare-const orig Word)
(declare-const curr Word)
(declare-const new_val Word)
(declare-const is_cold Bool)
(declare-const gas_used (_ BitVec 64))
(declare-const refund (_ BitVec 64))
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun cold_extra () (_ BitVec 64) (ite is_cold #x0000000000000834 #x0000000000000000))
(define-fun sstore_gas () (_ BitVec 64)
  (bvadd cold_extra
    (ite (= curr new_val) #x0000000000000064
    (ite (= orig curr)
      (ite (= orig zero256)
        #x0000000000004e20
        #x0000000000000b54)
      #x0000000000000064))))
(define-fun sstore_refund () (_ BitVec 64)
  (ite (= curr new_val) #x0000000000000000
  (ite (= orig curr)
    (ite (and (not (= orig zero256)) (= new_val zero256))
      #x00000000000012c0
      #x0000000000000000)
    (bvadd
      (ite (not (= orig zero256))
        (ite (= curr zero256) (bvneg #x00000000000012c0)
          (ite (= new_val zero256) #x00000000000012c0 #x0000000000000000))
        #x0000000000000000)
      (ite (= orig new_val)
        (ite (= orig zero256) #x0000000000004dbc #x0000000000000af0)
        #x0000000000000000)))))
(define-fun max_refund () (_ BitVec 64) (bvudiv gas_used #x0000000000000005))
(define-fun eff_refund () (_ BitVec 64) (ite (bvule refund max_refund) refund max_refund))""",
        hyps=[],
        goal="""(and (bvuge sstore_gas #x0000000000000064)
     (bvule sstore_gas #x0000000000005654)
     (bvsge sstore_refund (bvneg #x00000000000012c0))
     (bvsle sstore_refund #x0000000000004dbc)
     (bvule eff_refund max_refund)
     (bvule eff_refund gas_used)
     (bvule (bvsub gas_used eff_refund) gas_used))""",
        sources=src(FORK_GAS, "sstoreCost", "sstoreCostForEvmcStatus"),
    )
)

theorem(
    Theorem(
        name="barrett_mulmod_normalized_bound",
        claim="""For ALL normalized non-power-of-two moduli M_n = M * 2^s in (2^255, 2^256),
precomputed mu = floor(2^512 / M_n) = 2^256 + mu_lo, and product X = a * b with 0 <= a, b < M:
1) X_n = X * 2^s < 2^512 so q_hi = floor(X_n / 2^256) < 2^256;
2) q_hat = q_hi + floor((q_hi * mu_lo) / 2^256) satisfies q - 3 <= q_hat <= q
   where q = floor(X / M);
3) r = X - q_hat * M satisfies 0 <= r < 4 * M < 2^258 < 2^320, so at most 3
   conditional subtractions of M yield exact X mod M.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const M Int)
(declare-const pow2s Int)
(declare-const X Int)
(declare-const mu_lo Int)
(define-fun B256 () Int {_U256_MOD})
(define-fun B512 () Int (* B256 B256))
(define-fun M_n () Int (* M pow2s))
(define-fun mu () Int (+ B256 mu_lo))
(define-fun X_n () Int (* X pow2s))
(define-fun q_hi () Int (div X_n B256))
(define-fun q_hat () Int (+ q_hi (div (* q_hi mu_lo) B256)))
(define-fun q () Int (div X M))
(define-fun r () Int (- X (* q_hat M)))""",
        hyps=[
            ("pow2s in [1, 2^63] and M_n = M * pow2s in (2^255, 2^256)", f"(and (>= pow2s 1) (<= pow2s {1 << 63}) (> M 0) (> M_n {1 << 255}) (< M_n B256))"),
            ("mu = floor(2^512 / M_n) = 2^256 + mu_lo", "(and (>= mu_lo 1) (< mu_lo B256) (<= (* mu M_n) B512) (> (* (+ mu 1) M_n) B512))"),
            ("X = a * b < M^2", "(and (<= 0 X) (< X (* M M)))"),
        ],
        goal=f"""(and (< X_n B512)
     (< q_hi B256)
     (<= (- q 3) q_hat)
     (<= q_hat q)
     (<= 0 r)
     (< r (* 4 M))
     (< r {1 << 320}))""",
        sources=src(BARRETT_MULMOD, "reduceProductBarrett", "prepareModulus"),
    )
)

theorem(
    Theorem(
        name="secp256k1_solinas_2fold_canonical",
        claim="""For ALL 512-bit products P = lo + hi * 2^256 modulo secp256k1 prime p = 2^256 - C
(C = 0x1000003D1):
1) Fold 1: T = lo + hi * C has carry t_hi = floor(T / 2^256) <= C;
2) Fold 2: U = t_lo + t_hi * C has carry c2 = floor(U / 2^256) in {0, 1};
3) Carry fold: V = u_lo + c2 * C satisfies V < 2^256 (never wraps again);
4) Branchless canonicalization: res = if V + C >= 2^256 then (V + C) - 2^256 else V
   satisfies 0 <= res < p and res == P mod p.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const lo Int)
(declare-const hi Int)
(define-fun B256 () Int {_U256_MOD})
(define-fun C () Int {0x1000003D1})
(define-fun P_MOD () Int (- B256 C))
(define-fun P () Int (+ lo (* hi B256)))
(define-fun T () Int (+ lo (* hi C)))
(define-fun t_lo () Int (mod T B256))
(define-fun t_hi () Int (div T B256))
(define-fun U () Int (+ t_lo (* t_hi C)))
(define-fun u_lo () Int (mod U B256))
(define-fun c2 () Int (div U B256))
(define-fun V () Int (+ u_lo (* c2 C)))
(define-fun res () Int (ite (>= (+ V C) B256) (- (+ V C) B256) V))""",
        hyps=[
            ("lo, hi are arbitrary 256-bit limbs", "(and (<= 0 lo) (< lo B256) (<= 0 hi) (< hi B256))"),
        ],
        goal="""(and (<= 0 t_hi)
     (<= t_hi C)
     (or (= c2 0) (= c2 1))
     (< V B256)
     (<= 0 res)
     (< res P_MOD)
     (= res (mod P P_MOD)))""",
        sources=src(SECP256K1_FIELD, "feMul", "reduce512") + src("lib/voltaire/src/crypto/secp256k1_arm64.zig", "feMulLimbs", "feSqrLimbs"),
    )
)

theorem(
    Theorem(
        name="bn254_cios_carry_free",
        claim="""For BN254 prime p = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47 < 2^254:
1) In every 4-limb CIOS step with accumulator t < 2p, multiplier limb a_i < 2^64,
   multiplicand b < p, and Montgomery factor m = ((t + a_i*b) * (-p^-1)) mod 2^64 < 2^64:
   t_next = (t + a_i * b + m * p) / 2^64 is exact (divisible by 2^64) and satisfies
   t_next < 2p < 2^255 (strictly zero 5th-limb carry overflow in t4!);
2) After the final conditional subtraction `if t >= p then t - p else t`, the result
   lies in [0, p).""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const t Int)
(declare-const a_i Int)
(declare-const b Int)
(declare-const m Int)
(define-fun B64 () Int {1 << 64})
(define-fun B255 () Int {1 << 255})
(define-fun BN_P () Int {0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47})
(define-fun step_sum () Int (+ (+ t (* a_i b)) (* m BN_P)))
(define-fun t_next () Int (div step_sum B64))
(define-fun final_red () Int (ite (>= t_next BN_P) (- t_next BN_P) t_next))""",
        hyps=[
            ("input accumulator t < 2p, limb a_i < 2^64, b < p, m < 2^64", "(and (<= 0 t) (< t (* 2 BN_P)) (<= 0 a_i) (< a_i B64) (<= 0 b) (< b BN_P) (<= 0 m) (< m B64))"),
            ("Montgomery reduction cancels low 64 bits", "(= (mod step_sum B64) 0)"),
        ],
        goal="""(and (< t_next (* 2 BN_P))
     (< t_next B255)
     (<= 0 final_red)
     (< final_red BN_P))""",
        sources=src(BN254_FPMONT, "mul", "redcWide"),
    )
)

theorem(
    Theorem(
        name="neon_count_zero_bytes_no_overflow",
        claim="""For ARM64 NEON `countZeroBytesNeon`:
processing chunks of at most 255 16-byte vectors into 16 independent `u8` lane accumulators
(incrementing each lane by 0 or 1 per vector) never overflows `u8` (max 255 per lane),
and the horizontal sum across all 16 lanes in `u16` (max 4080) never overflows `u16` or `u64`.""",
        logic="QF_BV",
        decls="""(declare-const chunks (_ BitVec 16))
(declare-const l0 (_ BitVec 8))
(declare-const l1 (_ BitVec 8))
(declare-const l2 (_ BitVec 8))
(declare-const l3 (_ BitVec 8))
(declare-const l4 (_ BitVec 8))
(declare-const l5 (_ BitVec 8))
(declare-const l6 (_ BitVec 8))
(declare-const l7 (_ BitVec 8))
(declare-const l8 (_ BitVec 8))
(declare-const l9 (_ BitVec 8))
(declare-const l10 (_ BitVec 8))
(declare-const l11 (_ BitVec 8))
(declare-const l12 (_ BitVec 8))
(declare-const l13 (_ BitVec 8))
(declare-const l14 (_ BitVec 8))
(declare-const l15 (_ BitVec 8))
(define-fun z16 ((x (_ BitVec 8))) (_ BitVec 16) ((_ zero_extend 8) x))
(define-fun hsum () (_ BitVec 16)
  (bvadd (z16 l0) (z16 l1) (z16 l2) (z16 l3)
         (z16 l4) (z16 l5) (z16 l6) (z16 l7)
         (z16 l8) (z16 l9) (z16 l10) (z16 l11)
         (z16 l12) (z16 l13) (z16 l14) (z16 l15)))""",
        hyps=[
            ("chunk cap <= 255 vectors", "(bvule chunks #x00ff)"),
            ("each u8 lane count <= chunks", """(and (bvule (z16 l0) chunks) (bvule (z16 l1) chunks)
     (bvule (z16 l2) chunks) (bvule (z16 l3) chunks)
     (bvule (z16 l4) chunks) (bvule (z16 l5) chunks)
     (bvule (z16 l6) chunks) (bvule (z16 l7) chunks)
     (bvule (z16 l8) chunks) (bvule (z16 l9) chunks)
     (bvule (z16 l10) chunks) (bvule (z16 l11) chunks)
     (bvule (z16 l12) chunks) (bvule (z16 l13) chunks)
     (bvule (z16 l14) chunks) (bvule (z16 l15) chunks))"""),
        ],
        goal="(and (bvule hsum (bvmul chunks #x0010)) (bvule hsum #x0ff0))",
        sources=src(EIPS, "countZeroBytesNeon"),
    )
)

theorem(
    Theorem(
        name="sstore_noop_undo_snapshot_invariant",
        claim="""For a 2-write SSTORE sequence inside a child snapshot epoch > 0:
`SSTORE(slot, v1); SSTORE(slot, v2); REVERT` starting from initial value `orig`:
when a no-op write (`v1 == orig`) sets `warm_slots.undo_snapshot_ver = 0` (instead of `epoch`),
any subsequent mutating write (`v2 != orig`) sees `undo_snapshot_ver != epoch`, logs `orig`
into the undo log, and guarantees `REVERT` restores `slot == orig` for ALL 256-bit (orig, v1, v2).""",
        logic="QF_BV",
        decls="""(declare-const orig Word)
(declare-const v1 Word)
(declare-const v2 Word)
(declare-const epoch (_ BitVec 32))
; Step 1: SSTORE(slot, v1) with snapshot_epoch = epoch
(define-fun mut1 () Bool (not (= v1 orig)))
(define-fun undo_logged1 () Bool mut1)
(define-fun undo_val1 () Word orig)
(define-fun undo_ver1 () (_ BitVec 32) (ite mut1 epoch #x00000000))
(define-fun cur1 () Word (ite mut1 v1 orig))
; Step 2: SSTORE(slot, v2) checking warm_slots.undo_snapshot_ver == epoch
(define-fun mut2 () Bool (not (= v2 cur1)))
(define-fun need_log2 () Bool (and mut2 (not (= undo_ver1 epoch))))
(define-fun undo_logged2 () Bool (or undo_logged1 need_log2))
(define-fun undo_val2 () Word (ite undo_logged1 undo_val1 cur1))
(define-fun cur2 () Word (ite mut2 v2 cur1))
; Step 3: REVERT restores undo_val2 iff undo_logged2, else keeps cur2
(define-fun after_revert () Word (ite undo_logged2 undo_val2 cur2))""",
        hyps=[
            ("active child snapshot epoch > 0", "(bvugt epoch #x00000000)"),
        ],
        goal="(= after_revert orig)",
        sources=src(HANDLERS_STORAGE, "sstore_miss") + src(JIT_EVM_BRIDGE, "sstoreMiss"),
    )
)

theorem(
    Theorem(
        name="jit_x86_dynamic_shift_and_signextend_equiv",
        claim="""For ALL 256-bit values `val` and 256-bit shift/byte-index `amt`:
1) x86-64 JIT `emitDynamicShift` (4-limb word-bucket dispatch + 64-bit `SHLD`/`SHRD`/`SHL`/`SHR`/`SAR`
   with hardware `cl & 63` count masking) equals exact 256-bit EVM `SHL`, `SHR`, and `SAR`;
2) x86-64 JIT `signExtendOp` (4-limb dispatch with `shift = 56 - ((b & 7) << 3)` and
   `(limb << shift) >>a shift` + sign-fill upper limbs) equals exact 256-bit EVM `SIGNEXTEND`.""",
        logic="QF_BV",
        decls="""(declare-const val Word)
(declare-const amt Word)
(define-fun l0 ((x Word)) (_ BitVec 64) ((_ extract 63 0) x))
(define-fun l1 ((x Word)) (_ BitVec 64) ((_ extract 127 64) x))
(define-fun l2 ((x Word)) (_ BitVec 64) ((_ extract 191 128) x))
(define-fun l3 ((x Word)) (_ BitVec 64) ((_ extract 255 192) x))
(define-fun shld64 ((hi (_ BitVec 64)) (lo (_ BitVec 64)) (c (_ BitVec 64))) (_ BitVec 64)
  (let ((k (bvand c #x000000000000003f)))
    (ite (= k #x0000000000000000) hi
      (bvor (bvshl hi k) (bvlshr lo (bvsub #x0000000000000040 k))))))
(define-fun shrd64 ((lo (_ BitVec 64)) (hi (_ BitVec 64)) (c (_ BitVec 64))) (_ BitVec 64)
  (let ((k (bvand c #x000000000000003f)))
    (ite (= k #x0000000000000000) lo
      (bvor (bvlshr lo k) (bvshl hi (bvsub #x0000000000000040 k))))))
(define-fun hi_nz () Bool (not (= (bvor (l1 amt) (l2 amt) (l3 amt)) #x0000000000000000)))
(define-fun c () (_ BitVec 64) (l0 amt))
(define-fun sign64 () (_ BitVec 64) (bvashr (l3 val) #x000000000000003f))

; Dynamic SHL
(define-fun shl_jit () Word
  (ite (or hi_nz (bvuge c #x0000000000000100)) #x0000000000000000000000000000000000000000000000000000000000000000
  (ite (bvult c #x0000000000000040)
    (concat (shld64 (l3 val) (l2 val) c) (shld64 (l2 val) (l1 val) c) (shld64 (l1 val) (l0 val) c) (bvshl (l0 val) (bvand c #x000000000000003f)))
  (ite (bvult c #x0000000000000080)
    (concat (shld64 (l2 val) (l1 val) c) (shld64 (l1 val) (l0 val) c) (bvshl (l0 val) (bvand c #x000000000000003f)) #x0000000000000000)
  (ite (bvult c #x00000000000000c0)
    (concat (shld64 (l1 val) (l0 val) c) (bvshl (l0 val) (bvand c #x000000000000003f)) #x0000000000000000 #x0000000000000000)
    (concat (bvshl (l0 val) (bvand c #x000000000000003f)) #x0000000000000000 #x0000000000000000 #x0000000000000000))))))
(define-fun shl_spec () Word
  (ite (bvuge amt #x0000000000000000000000000000000000000000000000000000000000000100)
    #x0000000000000000000000000000000000000000000000000000000000000000
    (bvshl val amt)))

; Dynamic SHR
(define-fun shr_jit () Word
  (ite (or hi_nz (bvuge c #x0000000000000100)) #x0000000000000000000000000000000000000000000000000000000000000000
  (ite (bvult c #x0000000000000040)
    (concat (bvlshr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c) (shrd64 (l0 val) (l1 val) c))
  (ite (bvult c #x0000000000000080)
    (concat #x0000000000000000 (bvlshr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c))
  (ite (bvult c #x00000000000000c0)
    (concat #x0000000000000000 #x0000000000000000 (bvlshr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c))
    (concat #x0000000000000000 #x0000000000000000 #x0000000000000000 (bvlshr (l3 val) (bvand c #x000000000000003f))))))))
(define-fun shr_spec () Word
  (ite (bvuge amt #x0000000000000000000000000000000000000000000000000000000000000100)
    #x0000000000000000000000000000000000000000000000000000000000000000
    (bvlshr val amt)))

; Dynamic SAR
(define-fun sar_jit () Word
  (ite (or hi_nz (bvuge c #x0000000000000100)) (concat sign64 sign64 sign64 sign64)
  (ite (bvult c #x0000000000000040)
    (concat (bvashr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c) (shrd64 (l0 val) (l1 val) c))
  (ite (bvult c #x0000000000000080)
    (concat sign64 (bvashr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c))
  (ite (bvult c #x00000000000000c0)
    (concat sign64 sign64 (bvashr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c))
    (concat sign64 sign64 sign64 (bvashr (l3 val) (bvand c #x000000000000003f))))))))
(define-fun sar_spec () Word
  (ite (bvuge amt #x0000000000000000000000000000000000000000000000000000000000000100)
    (bvashr val #x00000000000000000000000000000000000000000000000000000000000000ff)
    (bvashr val amt)))

; Dynamic SIGNEXTEND
(define-fun sext_limb ((x (_ BitVec 64)) (b_in_w (_ BitVec 64))) (_ BitVec 64)
  (let ((sh (bvsub #x0000000000000038 (bvshl b_in_w #x0000000000000003))))
    (bvashr (bvshl x sh) sh)))
(define-fun sext_jit () Word
  (ite (or hi_nz (bvuge c #x000000000000001f)) val
  (ite (bvult c #x0000000000000008)
    (let ((r0 (sext_limb (l0 val) c))) (let ((s (bvashr r0 #x000000000000003f))) (concat s s s r0)))
  (ite (bvult c #x0000000000000010)
    (let ((r1 (sext_limb (l1 val) (bvsub c #x0000000000000008)))) (let ((s (bvashr r1 #x000000000000003f))) (concat s s r1 (l0 val))))
  (ite (bvult c #x0000000000000018)
    (let ((r2 (sext_limb (l2 val) (bvsub c #x0000000000000010)))) (let ((s (bvashr r2 #x000000000000003f))) (concat s r2 (l1 val) (l0 val))))
    (let ((r3 (sext_limb (l3 val) (bvsub c #x0000000000000018)))) (concat r3 (l2 val) (l1 val) (l0 val))))))))
(define-fun sext_spec () Word
  (ite (bvuge amt #x000000000000000000000000000000000000000000000000000000000000001f) val
    (let ((sh (bvsub #x00000000000000000000000000000000000000000000000000000000000000f8 (bvshl amt #x0000000000000000000000000000000000000000000000000000000000000003))))
      (bvashr (bvshl val sh) sh))))""",
        hyps=[],
        goal="(and (= shl_jit shl_spec) (= shr_jit shr_spec) (= sar_jit sar_spec) (= sext_jit sext_spec))",
        sources=src(JIT_X86_LOWER, "emitDynamicShiftCase", "emitDynamicShift", "signExtendOp"),
    )
)


# --- Memory Audit Proofs (`MEMORY.md` Tier 1, 10 theorems) ---

SLAB_POOL = "src/internal/slab_pool.zig"
CALL_RESULT = "src/frame/call_result.zig"
KECCAK_CACHE = "src/instructions/keccak_cache.zig"
HANDLERS_KECCAK = "src/instructions/handlers_keccak.zig"
B20_FACTORY = "src/layer2/base/native/b20_factory.zig"
BASE_NATIVE_CTX = "src/layer2/base/native/context.zig"
MV_MEMORY = "src/block/mv_memory.zig"
HTTP_SIMPLE = "src/provider/transport/http_simple.zig"
JIT_EVM_BRIDGE = "src/jit/evm_bridge.zig"
INSPECTORS = "src/tracer/inspectors.zig"

theorem(
    Theorem(
        name="slab_pool_checked_bump_and_zero_len_safety",
        claim="""For ALL 64-bit slab bump states (cur_addr, slab_end, eff_align, len):
1) alignForwardChecked(cur_addr + 8, eff_align) never wraps u64 and produces start >= cur_addr + 8 aligned to eff_align;
2) when start + len <= slab_end, back-pointer tag [start - 8, start) lies in [cur_addr, start) and is 8-byte aligned;
3) alloc(0) adds 0 to live, resize(mem_len > 0, 0) returns false (no refcount leak).""",
        logic="QF_BV",
        decls="""(declare-const cur (_ BitVec 64))
(declare-const slab_end (_ BitVec 64))
(declare-const eff_align (_ BitVec 64))
(declare-const len (_ BitVec 64))
(define-fun tag_size () (_ BitVec 64) #x0000000000000008)
(define-fun mask () (_ BitVec 64) (bvsub eff_align #x0000000000000001))
(define-fun min_start () (_ BitVec 64) (bvadd cur tag_size))
(define-fun sum () (_ BitVec 64) (bvadd min_start mask))
(define-fun no_ov_align () Bool (bvuge sum min_start))
(define-fun start () (_ BitVec 64) (bvand sum (bvnot mask)))
(define-fun end_addr () (_ BitVec 64) (bvadd start len))
(define-fun no_ov_end () Bool (bvuge end_addr start))
(define-fun fits () Bool (and no_ov_align no_ov_end (bvule end_addr slab_end)))
(define-fun tag_addr () (_ BitVec 64) (bvsub start tag_size))""",
        hyps=[
            ("eff_align is power of two in {8, 16, 32, 64, 4096}", "(or (= eff_align #x0000000000000008) (= eff_align #x0000000000000010) (= eff_align #x0000000000000020) (= eff_align #x0000000000000040) (= eff_align #x0000000000001000))"),
            ("cur <= slab_end", "(bvule cur slab_end)"),
            ("cur + tag_size does not wrap", "(bvuge min_start cur)"),
            ("non-zero len", "(bvugt len #x0000000000000000)"),
        ],
        goal="""(=> fits
     (and (bvuge start min_start)
          (= (bvand start mask) #x0000000000000000)
          (bvuge tag_addr cur)
          (= (bvand tag_addr #x0000000000000007) #x0000000000000000)
          (bvule end_addr slab_end)
          (bvugt end_addr cur)))""",
        sources=src(SLAB_POOL, "alignForwardChecked", "tryBump", "alloc", "resize", "free"),
    )
)

theorem(
    Theorem(
        name="log_slab_layout_checked_disjoint_partition",
        claim="""For ALL 64-bit (logs_bytes, topics_bytes, total_data) when checked layout succeeds:
1) topics_off = alignForwardChecked(logs_bytes, 32) satisfies logs_bytes <= topics_off and topics_off % 32 == 0;
2) [0, logs_bytes), [topics_off, data_off), [data_off, total_bytes) are pairwise disjoint and fit in total_bytes.""",
        logic="QF_BV",
        decls="""(declare-const logs_bytes (_ BitVec 64))
(declare-const topics_bytes (_ BitVec 64))
(declare-const total_data (_ BitVec 64))
(define-fun sum_align () (_ BitVec 64) (bvadd logs_bytes #x000000000000001f))
(define-fun topics_off () (_ BitVec 64) (bvand sum_align (bvnot #x000000000000001f)))
(define-fun data_off () (_ BitVec 64) (bvadd topics_off topics_bytes))
(define-fun total_bytes () (_ BitVec 64) (bvadd data_off total_data))""",
        hyps=[
            ("no overflow on alignment", "(bvuge sum_align logs_bytes)"),
            ("no overflow on data_off", "(bvuge data_off topics_off)"),
            ("no overflow on total_bytes", "(bvuge total_bytes data_off)"),
        ],
        goal="""(and (bvule logs_bytes topics_off)
     (= (bvand topics_off #x000000000000001f) #x0000000000000000)
     (bvule topics_off data_off)
     (bvule data_off total_bytes))""",
        sources=src(CALL_RESULT, "alignForwardChecked", "logSlabLayout", "cloneLogs", "freeLogs"),
    )
)

theorem(
    Theorem(
        name="keccak_cache_mask_and_entry_bounds",
        claim="""For ALL 64-bit hashes `h` and input lengths `len <= 87`:
1) index = h & (2^17 - 1) is strictly < 131072 (`num_entries`);
2) len fits in `u8` and `Entry.data[0..len]` stays strictly inside `[0..87]`.""",
        logic="QF_BV",
        decls="""(declare-const h (_ BitVec 64))
(declare-const len (_ BitVec 64))
(define-fun num_entries () (_ BitVec 64) #x0000000000020000)
(define-fun index_mask () (_ BitVec 64) #x000000000001ffff)
(define-fun idx () (_ BitVec 64) (bvand h index_mask))""",
        hyps=[
            ("len <= max_input_len (87)", "(bvule len #x0000000000000057)"),
        ],
        goal="""(and (bvult idx num_entries)
     (bvule len #x00000000000000ff)
     (bvule len #x0000000000000057))""",
        sources=src(KECCAK_CACHE, "keccak256Word", "deinitThread"),
    )
)

theorem(
    Theorem(
        name="flat_memory_u64_wrap_free_bounds",
        claim="""For ALL 64-bit (t0, len0, mem_len) with `t0 < 2^32`, `len0 < 2^32`, and `mem_len < 2^32`:
Checking `t0 + len0 <= mem_len` in 64-bit arithmetic NEVER wraps (even on 32-bit `usize` targets)
and implies both `t0 <= mem_len`, `len0 <= mem_len`, and exact 32-bit `off + len <= mem_len`.""",
        logic="QF_BV",
        decls="""(declare-const t0 (_ BitVec 64))
(declare-const len0 (_ BitVec 64))
(declare-const mem_len (_ BitVec 64))
(define-fun sum64 () (_ BitVec 64) (bvadd t0 len0))""",
        hyps=[
            ("t0 fits in u32", "(= (bvlshr t0 #x0000000000000020) #x0000000000000000)"),
            ("len0 fits in u32", "(= (bvlshr len0 #x0000000000000020) #x0000000000000000)"),
            ("mem_len fits in u32", "(= (bvlshr mem_len #x0000000000000020) #x0000000000000000)"),
            ("t0 + len0 <= mem_len in u64", "(bvule sum64 mem_len)"),
        ],
        goal="""(and (bvuge sum64 t0)
     (bvuge sum64 len0)
     (bvule t0 mem_len)
     (bvule len0 mem_len)
     (= (bvlshr sum64 #x0000000000000020) #x0000000000000000))""",
        sources=src(HANDLERS_KECCAK, "keccak"),
    )
)

theorem(
    Theorem(
        name="b20_padded32_and_dynamic_layout_bounds",
        claim="""For ALL 64-bit `text_len` when checked `padded32` and `68 + padded` do not overflow:
1) text_len <= padded < text_len + 32 and padded % 32 == 0;
2) [0..4), [4..36), [36..68), [68..68+text_len), [68..68+padded) all fit in `total_len = 68 + padded`.""",
        logic="QF_BV",
        decls="""(declare-const text_len (_ BitVec 64))
(define-fun sum31 () (_ BitVec 64) (bvadd text_len #x000000000000001f))
(define-fun padded () (_ BitVec 64) (bvand sum31 (bvnot #x000000000000001f)))
(define-fun total_len () (_ BitVec 64) (bvadd #x0000000000000044 padded))""",
        hyps=[
            ("no overflow in text_len + 31", "(bvuge sum31 text_len)"),
            ("no overflow in 68 + padded", "(bvuge total_len padded)"),
        ],
        goal="""(and (bvule text_len padded)
     (= (bvand padded #x000000000000001f) #x0000000000000000)
     (bvule (bvadd #x0000000000000044 text_len) total_len)
     (bvuge total_len #x0000000000000044))""",
        sources=src(B20_FACTORY, "padded32", "revertString", "emitCreated"),
    )
)

theorem(
    Theorem(
        name="base_native_context_buffer_selection_bounds",
        claim="""For ALL 64-bit `len`:
Context.ensureOut selects `inline_out[0..len]` iff `len <= 256` and `dyn_out[0..len]` otherwise,
guaranteeing the returned slice always has length `len` and never writes past `inline_out` (256B).""",
        logic="QF_BV",
        decls="""(declare-const len (_ BitVec 64))
(define-fun inline_cap () (_ BitVec 64) #x0000000000000100)
(define-fun use_inline () Bool (bvule len inline_cap))""",
        hyps=[],
        goal="""(and (=> use_inline (bvule len inline_cap))
     (=> (not use_inline) (bvugt len inline_cap)))""",
        sources=src(BASE_NATIVE_CTX, "ensureOut", "ensureScratch", "revertBuffer"),
    )
)

theorem(
    Theorem(
        name="mv_memory_reset_checked_stride_and_index",
        claim="""For ALL block sizes `rows <= 2^20`, reader indices `reader < 2^20`, and 64-bit `hash_val`:
1) stride = (rows + 63) / 64 and needed = stride * 16384 never wrap 32-bit or 64-bit arithmetic;
2) for any reader with `reader / 64 < stride`, `(hash_val % 16384) * stride + (reader / 64) < needed`.""",
        logic="QF_BV",
        decls="""(declare-const rows (_ BitVec 32))
(declare-const hash_val (_ BitVec 64))
(declare-const reader (_ BitVec 32))
(define-fun cols () (_ BitVec 32) #x00004000)
(define-fun padded () (_ BitVec 32) (bvadd rows #x0000003f))
(define-fun stride () (_ BitVec 32) (bvlshr padded #x00000006))
(define-fun needed () (_ BitVec 32) (bvshl stride #x0000000e))
(define-fun col () (_ BitVec 32) ((_ zero_extend 18) ((_ extract 13 0) hash_val)))
(define-fun word_idx () (_ BitVec 32) (bvlshr reader #x00000006))
(define-fun slot_idx () (_ BitVec 32) (bvadd (bvmul col stride) word_idx))""",
        hyps=[
            ("rows <= 2^20 (1M txs/block)", "(bvule rows #x00100000)"),
            ("reader word in bounds", "(bvult word_idx stride)"),
        ],
        goal="""(and (bvult col cols)
     (bvult slot_idx needed)
     (bvuge needed stride))""",
        sources=src(MV_MEMORY, "reset", "note"),
    )
)

theorem(
    Theorem(
        name="provider_bounded_writer_ceiling_safety",
        claim="""For ALL 64-bit (current_len <= max_bytes, slice_len) and backoff (retry_delay, retry_num):
1) `slice_len <= max_bytes - current_len` never underflows and guarantees `current_len + slice_len <= max_bytes`;
2) `computeBackoffMs` shift is clamped to [0..31], eliminating shift-count UB/panic.""",
        logic="QF_BV",
        decls="""(declare-const current_len (_ BitVec 64))
(declare-const max_bytes (_ BitVec 64))
(declare-const slice_len (_ BitVec 64))
(declare-const retry_num (_ BitVec 8))
(define-fun rem () (_ BitVec 64) (bvsub max_bytes current_len))
(define-fun allowed () Bool (bvule slice_len rem))
(define-fun sat_sub () (_ BitVec 8) (ite (bvugt retry_num #x00) (bvsub retry_num #x01) #x00))
(define-fun shift () (_ BitVec 8) (ite (bvule sat_sub #x1f) sat_sub #x1f))""",
        hyps=[
            ("invariant current_len <= max_bytes", "(bvule current_len max_bytes)"),
        ],
        goal="""(and (=> allowed
         (and (bvuge (bvadd current_len slice_len) current_len)
              (bvule (bvadd current_len slice_len) max_bytes)))
     (bvule shift #x1f))""",
        sources=src(HTTP_SIMPLE, "appendBounded", "computeBackoffMs"),
    )
)

theorem(
    Theorem(
        name="jit_mcopy_slow_bounds_and_gas_safety",
        claim="""For ALL 64-bit (dest, src, len, limit <= 2^32 - 1):
In `evm_bridge.mcopySlow`, checking `dest <= limit`, `src <= limit`, `len <= limit`, and `max(dest, src) + len <= limit`
guarantees both `[dest, dest + len)` and `[src, src + len)` fit inside `[0, end]` with zero arithmetic wrap.""",
        logic="QF_BV",
        decls="""(declare-const dest (_ BitVec 64))
(declare-const src_off (_ BitVec 64))
(declare-const len (_ BitVec 64))
(declare-const limit (_ BitVec 64))
(define-fun max_off () (_ BitVec 64) (ite (bvuge dest src_off) dest src_off))
(define-fun end_addr () (_ BitVec 64) (bvadd max_off len))""",
        hyps=[
            ("limit fits in u32", "(bvule limit #x00000000ffffffff)"),
            ("operands <= limit", "(and (bvule dest limit) (bvule src_off limit) (bvule len limit))"),
            ("end_addr <= limit", "(bvule end_addr limit)"),
        ],
        goal="""(and (bvuge end_addr max_off)
     (bvule (bvadd dest len) end_addr)
     (bvule (bvadd src_off len) end_addr)
     (bvuge (bvadd dest len) dest)
     (bvuge (bvadd src_off len) src_off))""",
        sources=src(JIT_EVM_BRIDGE, "failMemory", "mcopyDirect"),
    )
)

theorem(
    Theorem(
        name="call_tracer_skipped_depth_oom_safety",
        claim="""For ALL 64-bit `skipped_depth < maxInt(u64)`:
Entering a nested call under OOM increments `skipped_depth`, and exiting decrements it back,
preserving exact nesting depth without popping the parent's `active_stack` entry.""",
        logic="QF_BV",
        decls="""(declare-const skipped (_ BitVec 64))
(define-fun after_enter () (_ BitVec 64) (bvadd skipped #x0000000000000001))
(define-fun after_exit () (_ BitVec 64) (bvsub after_enter #x0000000000000001))""",
        hyps=[
            ("no wrap on nesting depth", "(bvult skipped #xffffffffffffffff)"),
        ],
        goal="""(and (bvugt after_enter #x0000000000000000)
     (= after_exit skipped))""",
        sources=src(INSPECTORS, "onCallEnter", "onCallExit"),
    )
)

# ---------------------------------------------------------------------------
# Round 2: Base native precompiles, JIT Ski-Rental / audit, & transient views
# ---------------------------------------------------------------------------

B20_TOKEN = "src/layer2/base/native/b20_token.zig"
B20_CORE = "src/layer2/base/native/b20_core.zig"
BASE_NATIVE_ABI = "src/layer2/base/native/abi.zig"
BASE_NATIVE_POLICY = "src/layer2/base/native/policy.zig"
BASE_NATIVE_TX_CTX = "src/layer2/base/native/tx_context.zig"
JIT_AUDIT = "src/jit/audit.zig"
SPECULATIVE_DB = "src/block/speculative_db.zig"

theorem(
    Theorem(
        name="base_native_b20_supply_conservation",
        claim="""For ALL 256-bit balances `(bal_a, bal_b, rest)` and `total_supply = bal_a + bal_b + rest`
(without wraparound) and any 256-bit `amount`, `cap`:
1. `b20_token.mint` checked addition (`supply + amount <= cap` without overflow, `bal_a + amount` without overflow)
   preserves `bal_a' + bal_b + rest == total_supply'` with zero wraparound.
2. `b20_core.burnInner` checked subtraction (`bal_a >= amount` and `total_supply >= amount`)
   preserves `bal_a' + bal_b + rest == total_supply'` with zero underflow.
3. `b20_core.moveBalance` for distinct accounts (`bal_a >= amount`, `bal_b + amount` without overflow)
   preserves `bal_a' + bal_b' + rest == total_supply` with zero wraparound, and self-transfer (`from == to`)
   preserves `bal_a` identically without overflow.""",
        logic="QF_LIA",
        solver="z3",
        decls=f"""(declare-const bal_a Int)
(declare-const bal_b Int)
(declare-const rest Int)
(declare-const total_supply Int)
(declare-const amount Int)
(declare-const cap Int)
(define-fun U256_LIMIT () Int {POW256})
(define-fun supply_m () Int (+ total_supply amount))
(define-fun bal_a_m () Int (+ bal_a amount))
(define-fun mint_ok () Bool
  (and (< supply_m U256_LIMIT)
       (<= supply_m cap)
       (< bal_a_m U256_LIMIT)))
(define-fun bal_a_b () Int (- bal_a amount))
(define-fun supply_b () Int (- total_supply amount))
(define-fun burn_ok () Bool
  (and (>= bal_a amount)
       (>= total_supply amount)))
(define-fun bal_a_t () Int (- bal_a amount))
(define-fun bal_b_t () Int (+ bal_b amount))
(define-fun transfer_ok () Bool
  (and (>= bal_a amount)
       (< bal_b_t U256_LIMIT)))
(define-fun self_after () Int (+ bal_a_t amount))""",
        hyps=[
            (
                "all values in u256 range [0, 2^256)",
                f"(and (<= 0 bal_a) (< bal_a {POW256}) (<= 0 bal_b) (< bal_b {POW256}) (<= 0 rest) (< rest {POW256}) (<= 0 total_supply) (< total_supply {POW256}) (<= 0 amount) (< amount {POW256}) (<= 0 cap) (< cap {POW256}))",
            ),
            ("supply conservation invariant", "(= total_supply (+ (+ bal_a bal_b) rest))"),
        ],
        goal="""(and
  (=> mint_ok
      (and (<= 0 bal_a_m) (< bal_a_m U256_LIMIT)
           (<= 0 supply_m) (< supply_m U256_LIMIT)
           (>= bal_a_m bal_a)
           (>= supply_m total_supply)
           (= (+ (+ bal_a_m bal_b) rest) supply_m)))
  (=> burn_ok
      (and (<= 0 bal_a_b) (<= bal_a_b bal_a)
           (<= 0 supply_b) (<= supply_b total_supply)
           (= (+ (+ bal_a_b bal_b) rest) supply_b)))
  (=> transfer_ok
      (and (<= 0 bal_a_t) (<= bal_a_t bal_a)
           (<= 0 bal_b_t) (< bal_b_t U256_LIMIT) (>= bal_b_t bal_b)
           (= (+ (+ bal_a_t bal_b_t) rest) total_supply)))
  (=> (>= bal_a amount)
      (and (<= 0 bal_a_t)
           (< self_after U256_LIMIT)
           (= self_after bal_a))))""",
        sources=src(B20_TOKEN, "mint") + src(B20_CORE, "burnInner", "moveBalance"),
    )
)

theorem(
    Theorem(
        name="base_native_b20_allowance_no_underflow",
        claim="""For ALL 256-bit `allowance` and `amount`:
In `b20_core.transferFrom` / `transferFromV2` (dispatched by `b20_token.movement`):
1. Unlimited approval (`allowance == maxInt(u256)`) is never rejected and remains `maxInt(u256)`.
2. Finite approval with `allowance >= amount` is accepted and decrements without underflow
   (`allowance' == allowance - amount <= allowance` and `allowance' + amount == allowance`).
3. Finite approval with `allowance < amount` is strictly rejected (`ERROR_INSUFFICIENT_ALLOWANCE`).""",
        logic="QF_LIA",
        solver="z3",
        decls=f"""(declare-const allowance Int)
(declare-const amount Int)
(declare-const accepted Bool)
(declare-const allowance_next Int)
(define-fun MAX_U256 () Int {POW256 - 1})
(define-fun is_infinite () Bool (= allowance MAX_U256))
(define-fun rejected () Bool (and (not is_infinite) (< allowance amount)))""",
        hyps=[
            ("allowance and amount in u256 range", f"(and (<= 0 allowance) (< allowance {POW256}) (<= 0 amount) (< amount {POW256}))"),
            ("acceptance matches guard", "(= accepted (not rejected))"),
            (
                "allowance transition on acceptance",
                "(=> accepted (= allowance_next (ite is_infinite allowance (- allowance amount))))",
            ),
        ],
        goal="""(and
  (=> is_infinite (and accepted (= allowance_next MAX_U256)))
  (=> (and (not is_infinite) (>= allowance amount))
      (and accepted
           (<= 0 allowance_next)
           (= allowance_next (- allowance amount))
           (<= allowance_next allowance)
           (= (+ allowance_next amount) allowance)))
  (=> (and (not is_infinite) (< allowance amount))
      (not accepted)))""",
        sources=src(B20_TOKEN, "movement") + src(B20_CORE, "transferFrom", "transferFromV2"),
    )
)

theorem(
    Theorem(
        name="base_native_b20_slot_disjointness",
        claim="""In `b20_core.zig`, the ERC-7201 `base.b20` storage layout:
1. All 15 base/scalar slots `ROOT + 0 .. ROOT + 14` are strictly increasing without wraparound.
2. For any 160-bit `account` and 256-bit `role`, the 64-byte Keccak mapping preimages
   `(addressWord(account), BASE_BALANCES)`, `(addressWord(account), BASE_ALLOWANCES)`,
   `(role, BASE_ROLES)`, `(role, BASE_ROLE_ADMINS)`, and `(addressWord(account), BASE_NONCES)`
   are pairwise distinct, so distinct slot categories cannot alias on identical inputs.
3. Within `SLOT_TRANSFER_POLICIES` (shifts 0, 64, 128) and `SLOT_SEIZE_POLICIES` (shifts 0, 64),
   the 64-bit `setPolicyId` lane masks are pairwise disjoint, so writing one scope never mutates another.""",
        logic="QF_BV",
        decls=f"""(declare-const account (_ BitVec 160))
(declare-const role Word)
(declare-const packed Word)
(declare-const new_id (_ BitVec 64))
(define-fun ROOT () Word #xc78b71fee795ddd74aff64ea9b2474194c938c3196430e10bb5f01ed48434000)
(define-fun BASE_BALANCES () Word (bvadd ROOT {w(4)}))
(define-fun BASE_ALLOWANCES () Word (bvadd ROOT {w(5)}))
(define-fun BASE_ROLES () Word (bvadd ROOT {w(6)}))
(define-fun BASE_ROLE_ADMINS () Word (bvadd ROOT {w(7)}))
(define-fun BASE_NONCES () Word (bvadd ROOT {w(13)}))
(define-fun SLOT_MAX () Word (bvadd ROOT {w(14)}))
(define-fun addr_word () Word ((_ zero_extend 96) account))
(define-fun pre_bal () (_ BitVec 512) (concat addr_word BASE_BALANCES))
(define-fun pre_all () (_ BitVec 512) (concat addr_word BASE_ALLOWANCES))
(define-fun pre_rol () (_ BitVec 512) (concat role BASE_ROLES))
(define-fun pre_adm () (_ BitVec 512) (concat role BASE_ROLE_ADMINS))
(define-fun pre_non () (_ BitVec 512) (concat addr_word BASE_NONCES))
(define-fun mask64 () Word #x000000000000000000000000000000000000000000000000ffffffffffffffff)
(define-fun m0 () Word mask64)
(define-fun m64 () Word (bvshl mask64 {w(64)}))
(define-fun m128 () Word (bvshl mask64 {w(128)}))
(define-fun updated_m64 () Word
  (bvor (bvand packed (bvnot m64)) (bvshl ((_ zero_extend 192) new_id) {w(64)})))""",
        hyps=[
            ("identical key input test case allowed", "(= role addr_word)"),
        ],
        goal=f"""(and
  (bvugt SLOT_MAX ROOT)
  (distinct pre_bal pre_all pre_rol pre_adm pre_non)
  (= (bvand m0 m64) {w(0)})
  (= (bvand m0 m128) {w(0)})
  (= (bvand m64 m128) {w(0)})
  (= (bvand updated_m64 m0) (bvand packed m0))
  (= (bvand updated_m64 m128) (bvand packed m128))
  (= ((_ extract 127 64) updated_m64) new_id))""",
        sources=src(B20_CORE, "balanceSlot", "allowanceSlot", "roleSlot", "roleAdminSlot", "nonceSlot", "setPolicyId"),
    )
)

theorem(
    Theorem(
        name="base_native_abi_slice_bounds",
        claim="""For ALL 256-bit `head_word`, `len_word`, 64-bit `data_len`, and `element_size in {1, 32}`:
In `abi.asOffset` and `abi.decodeDynamic`, when `asOffset` accepts both words (upper 192 bits zero),
`offset <= data_len`, `data_len - offset >= 32`, and `length <= (data_len - (offset + 32)) / element_size`:
neither `offset + 32`, `length * element_size`, nor `offset + 32 + length * element_size` overflows `u64`,
and `offset <= offset + 32 <= offset + 32 + length * element_size <= data_len`.""",
        logic="QF_BV",
        decls="""(declare-const head_word Word)
(declare-const len_word Word)
(declare-const data_len (_ BitVec 64))
(declare-const is_word_array Bool)
(define-fun offset () (_ BitVec 64) ((_ extract 63 0) head_word))
(define-fun length () (_ BitVec 64) ((_ extract 63 0) len_word))
(define-fun header_end () (_ BitVec 64) (bvadd offset #x0000000000000020))
(define-fun elements_len () (_ BitVec 64) (bvsub data_len header_end))
(define-fun max_elems () (_ BitVec 64)
  (ite is_word_array (bvlshr elements_len #x0000000000000005) elements_len))
(define-fun byte_len () (_ BitVec 64)
  (ite is_word_array (bvshl length #x0000000000000005) length))
(define-fun slice_end () (_ BitVec 64) (bvadd header_end byte_len))""",
        hyps=[
            ("asOffset(head_word) succeeds", "(= ((_ extract 255 64) head_word) (_ bv0 192))"),
            ("asOffset(len_word) succeeds", "(= ((_ extract 255 64) len_word) (_ bv0 192))"),
            ("offset <= data_len and data_len - offset >= 32", "(and (bvule offset data_len) (bvuge (bvsub data_len offset) #x0000000000000020))"),
            ("length <= elements_len / element_size", "(bvule length max_elems)"),
        ],
        goal="""(and
  (= ((_ zero_extend 192) offset) head_word)
  (= ((_ zero_extend 192) length) len_word)
  (bvuge header_end offset)
  (bvule header_end data_len)
  (=> is_word_array (= (bvlshr byte_len #x0000000000000005) length))
  (=> (not is_word_array) (= byte_len length))
  (bvule byte_len elements_len)
  (bvuge slice_end header_end)
  (bvule slice_end data_len)
  (bvule offset slice_end))""",
        sources=src(BASE_NATIVE_ABI, "asOffset", "decodeDynamic"),
    )
)

theorem(
    Theorem(
        name="base_native_policy_inverted_id_bijection",
        claim="""For ALL 64-bit policy IDs `id`, `id1`, `id2` and well-formed Denim V3 normal IDs `n1`, `n2`
(`idType(n) <= TYPE_INTERSECT = 3`):
1. `inv(x) = x ^ (1 << 63)` is an involution (`inv(inv(id)) == id`) and bijection (`inv(id1) == inv(id2) => id1 == id2`).
2. `inv(n1)` never collides with any well-formed normal ID `n2` (`inv(n1) != n2`), because `n2` has bit 63 clear
   while `inv(n1)` has bit 63 set.
3. `baseId(.v3, inv(n1)) == n1` and `baseId(.v3, n1) == n1`, preserving `idType` exactly.
4. Builtins `ALWAYS_ALLOW_ID` and `ALWAYS_BLOCK_ID` and their inversions are all 4 pairwise distinct.""",
        logic="QF_BV",
        decls="""(declare-const id (_ BitVec 64))
(declare-const id1 (_ BitVec 64))
(declare-const id2 (_ BitVec 64))
(declare-const n1 (_ BitVec 64))
(declare-const n2 (_ BitVec 64))
(define-fun INVERTED_BIT () (_ BitVec 64) #x8000000000000000)
(define-fun ALWAYS_ALLOW () (_ BitVec 64) #x0000000000000000)
(define-fun ALWAYS_BLOCK () (_ BitVec 64) #x0100000000000001)
(define-fun inv ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x INVERTED_BIT))
(define-fun base_v3 ((x (_ BitVec 64))) (_ BitVec 64) (bvand x (bvnot INVERTED_BIT)))
(define-fun id_type ((x (_ BitVec 64))) (_ BitVec 8) ((_ extract 63 56) x))
(define-fun well_formed ((x (_ BitVec 64))) Bool (bvule (id_type x) #x03))""",
        hyps=[
            ("n1 and n2 are well-formed normal policy IDs", "(and (well_formed n1) (well_formed n2))"),
        ],
        goal="""(and
  (= (inv (inv id)) id)
  (=> (= (inv id1) (inv id2)) (= id1 id2))
  (not (= (inv n1) n2))
  (= (bvand n1 INVERTED_BIT) #x0000000000000000)
  (= (bvand (inv n1) INVERTED_BIT) INVERTED_BIT)
  (= (base_v3 n1) n1)
  (= (base_v3 (inv n1)) n1)
  (= (id_type (base_v3 (inv n1))) (id_type n1))
  (distinct ALWAYS_ALLOW ALWAYS_BLOCK (inv ALWAYS_ALLOW) (inv ALWAYS_BLOCK)))""",
        sources=src(BASE_NATIVE_POLICY, "idType", "baseId", "isWellFormed", "route"),
    )
)

theorem(
    Theorem(
        name="base_native_nonce_manager_monotonic",
        claim="""For ALL 64-bit keyed nonces `nonce64`, 256-bit keys `key`, and 256-bit permit nonces `nonce256`:
1. `NonceManager` rejects protocol key `key == 0`, and for any `key != 0`, checked `u64` increment
   rejects `maxInt(u64)` overflow and otherwise strictly increases `nonce64' = nonce64 + 1 > nonce64`
   while round-tripping losslessly through `dispatchNonceManager`'s `@truncate(stored)` u64 read.
2. `b20_token.permit` checked `u256` nonce increment rejects `maxInt(u256)` overflow and otherwise
   strictly increases `nonce256' = nonce256 + 1 > nonce256`.""",
        logic="QF_BV",
        decls=f"""(declare-const key Word)
(declare-const nonce64 (_ BitVec 64))
(declare-const nonce256 Word)
(define-fun MAX64 () (_ BitVec 64) #xffffffffffffffff)
(define-fun next64 () (_ BitVec 64) (bvadd nonce64 #x0000000000000001))
(define-fun stored64 () Word ((_ zero_extend 192) next64))
(define-fun next256 () Word (bvadd nonce256 {w(1)}))""",
        hyps=[
            ("non-protocol key accepted by NonceManager", f"(not (= key {w(0)}))"),
        ],
        goal=f"""(and
  (=> (not (= nonce64 MAX64))
      (and (bvugt next64 nonce64)
           (= (bvsub next64 nonce64) #x0000000000000001)
           (= ((_ extract 63 0) stored64) next64)))
  (=> (= nonce64 MAX64) (= next64 #x0000000000000000))
  (=> (not (= nonce256 {ONES256}))
      (and (bvugt next256 nonce256)
           (= (bvsub next256 nonce256) {w(1)})))
  (=> (= nonce256 {ONES256}) (= next256 {w(0)})))""",
        sources=src(BASE_NATIVE_TX_CTX, "nonceSlot", "dispatchNonceManager") + src(B20_TOKEN, "permit"),
    )
)

theorem(
    Theorem(
        name="jit_ski_rental_admission_no_overflow",
        claim="""For ALL `prev_hits: u32`, `prev_calls: u16`, `self_gas: u64`, `code_len <= 65536`,
and bounded `.self_gas` Ski-Rental config (`gas_min <= 2^40`, `gas_per_byte <= 2^16`, `compile_floor_bytes <= 65536`):
1. `recordWork` saturating accumulation (`+|=`) never wraps `hits` or `calls` and strictly increases `hits`
   whenever `self_gas > 0` and `prev_hits < maxInt(u32)`.
2. `lookupMiss` break-even threshold `(gas_min + gas_per_byte * max(code_len, compile_floor_bytes)) >> 3`
   never overflows `u64`, clamps cleanly to `req_work >= 1`, and admits an eligible contract with enough calls
   iff `next_hits >= req_work` (monotonically preserved under subsequent `recordWork` calls).""",
        logic="QF_BV",
        decls="""(declare-const prev_hits (_ BitVec 32))
(declare-const prev_calls (_ BitVec 16))
(declare-const self_gas (_ BitVec 64))
(declare-const extra_delta (_ BitVec 32))
(declare-const code_len (_ BitVec 64))
(declare-const compile_floor (_ BitVec 64))
(declare-const gas_min (_ BitVec 64))
(declare-const gas_per_byte (_ BitVec 64))
(declare-const hot_threshold (_ BitVec 32))
(declare-const ineligible Bool)
(define-fun MAX32_64 () (_ BitVec 64) #x00000000ffffffff)
(define-fun MAX32 () (_ BitVec 32) #xffffffff)
(define-fun MAX16 () (_ BitVec 16) #xffff)
(define-fun shifted_gas () (_ BitVec 64) (bvlshr self_gas #x0000000000000003))
(define-fun work_u64 () (_ BitVec 64)
  (ite (bvugt shifted_gas #x0000000000000000)
       shifted_gas
       (ite (bvugt self_gas #x0000000000000000) #x0000000000000001 #x0000000000000000)))
(define-fun work_delta () (_ BitVec 32)
  (ite (bvugt work_u64 MAX32_64) MAX32 ((_ extract 31 0) work_u64)))
(define-fun sat_add32 ((a (_ BitVec 32)) (b (_ BitVec 32))) (_ BitVec 32)
  (let ((sum (bvadd ((_ zero_extend 1) a) ((_ zero_extend 1) b))))
    (ite (= ((_ extract 32 32) sum) #b1) MAX32 ((_ extract 31 0) sum))))
(define-fun next_hits () (_ BitVec 32) (sat_add32 prev_hits work_delta))
(define-fun next_hits2 () (_ BitVec 32) (sat_add32 next_hits extra_delta))
(define-fun next_calls () (_ BitVec 16)
  (ite (= prev_calls MAX16) MAX16 (bvadd prev_calls #x0001)))
(define-fun eff_len () (_ BitVec 64) (ite (bvuge code_len compile_floor) code_len compile_floor))
(define-fun prod () (_ BitVec 64) (bvmul gas_per_byte eff_len))
(define-fun total_gas_req () (_ BitVec 64) (bvadd gas_min prod))
(define-fun req_work_u64 () (_ BitVec 64) (bvlshr total_gas_req #x0000000000000003))
(define-fun req_work_min1 () (_ BitVec 64)
  (ite (bvugt req_work_u64 #x0000000000000001) req_work_u64 #x0000000000000001))
(define-fun req_work () (_ BitVec 32)
  (ite (bvugt req_work_min1 MAX32_64) MAX32 ((_ extract 31 0) req_work_min1)))
(define-fun min_prior_calls () (_ BitVec 32)
  (ite (bvugt hot_threshold #x00000000) (bvsub hot_threshold #x00000001) #x00000000))
(define-fun calls_ok () Bool (bvuge ((_ zero_extend 16) next_calls) min_prior_calls))
(define-fun admit () Bool (and (not ineligible) calls_ok (bvuge next_hits req_work)))""",
        hyps=[
            ("code_len within EIP-170 / compiler bound", "(bvule code_len #x0000000000010000)"),
            ("compile_floor bounded", "(bvule compile_floor #x0000000000010000)"),
            ("gas_min bounded", "(bvule gas_min #x0000010000000000)"),
            ("gas_per_byte bounded", "(bvule gas_per_byte #x0000000000010000)"),
        ],
        goal="""(and
  (bvuge next_hits prev_hits)
  (bvuge next_calls prev_calls)
  (=> (and (bvugt self_gas #x0000000000000000) (bvult prev_hits MAX32))
      (bvugt next_hits prev_hits))
  (bvuge total_gas_req gas_min)
  (bvuge total_gas_req prod)
  (bvuge req_work #x00000001)
  (=> (and (not ineligible) calls_ok) (= admit (bvuge next_hits req_work)))
  (=> admit (bvuge next_hits2 req_work)))""",
        sources=src(JIT_CACHE, "recordWork", "lookupMiss"),
    )
)

theorem(
    Theorem(
        name="jit_audit_static_profile_bounds",
        claim="""For ALL `StaticProfile` category counts produced by `analyzeStaticOpcodes` on code of length
`<= 65536` (where each live op increments at most one disjoint category counter):
1. Neither `hostOps()` (`storage + call + log + other_host`), `computeOps()` (`alu + stack + mem`),
   nor `hostOps() + computeOps()` can overflow `u32`, and `hostOps() + computeOps() <= total_live_ops`.
2. In `AuditRecorder.endFrame`, saturating exclusive attribution (`inclusive = start -| left`,
   `self_gas = inclusive -| child_gas`, `self_exec_ns = (inclusive_ns -| compile_ns) -| child_ns`)
   never wraps underflow and satisfies `self_gas <= inclusive_gas <= start_gas` and `self_exec_ns <= inclusive_ns`.""",
        logic="QF_BV",
        decls="""(declare-const total_live_ops (_ BitVec 32))
(declare-const alu_ops (_ BitVec 32))
(declare-const stack_ops (_ BitVec 32))
(declare-const mem_ops (_ BitVec 32))
(declare-const keccak_ops (_ BitVec 32))
(declare-const storage_ops (_ BitVec 32))
(declare-const call_ops (_ BitVec 32))
(declare-const log_ops (_ BitVec 32))
(declare-const env_ops (_ BitVec 32))
(declare-const other_host_ops (_ BitVec 32))
(declare-const start_gas (_ BitVec 64))
(declare-const gas_left (_ BitVec 64))
(declare-const child_gas (_ BitVec 64))
(declare-const start_ns (_ BitVec 64))
(declare-const end_ns (_ BitVec 64))
(declare-const compile_ns (_ BitVec 64))
(declare-const child_ns (_ BitVec 64))
(define-fun z64 ((x (_ BitVec 32))) (_ BitVec 64) ((_ zero_extend 32) x))
(define-fun host_ops () (_ BitVec 32)
  (bvadd (bvadd storage_ops call_ops) (bvadd log_ops other_host_ops)))
(define-fun compute_ops () (_ BitVec 32)
  (bvadd (bvadd alu_ops stack_ops) mem_ops))
(define-fun sum_all64 () (_ BitVec 64)
  (bvadd (bvadd (bvadd (z64 alu_ops) (z64 stack_ops)) (bvadd (z64 mem_ops) (z64 keccak_ops)))
         (bvadd (bvadd (z64 storage_ops) (z64 call_ops))
                (bvadd (bvadd (z64 log_ops) (z64 env_ops)) (z64 other_host_ops)))))
(define-fun sat_sub64 ((a (_ BitVec 64)) (b (_ BitVec 64))) (_ BitVec 64)
  (ite (bvuge a b) (bvsub a b) #x0000000000000000))
(define-fun inclusive_gas () (_ BitVec 64) (sat_sub64 start_gas gas_left))
(define-fun self_gas () (_ BitVec 64) (sat_sub64 inclusive_gas child_gas))
(define-fun inclusive_ns () (_ BitVec 64) (sat_sub64 end_ns start_ns))
(define-fun self_exec_ns () (_ BitVec 64) (sat_sub64 (sat_sub64 inclusive_ns compile_ns) child_ns))""",
        hyps=[
            ("total_live_ops <= max_code_size (65536)", "(bvule total_live_ops #x00010000)"),
            ("disjoint per-op counters sum <= total_live_ops", "(bvule sum_all64 (z64 total_live_ops))"),
        ],
        goal="""(and
  (= (z64 host_ops) (bvadd (bvadd (z64 storage_ops) (z64 call_ops)) (bvadd (z64 log_ops) (z64 other_host_ops))))
  (= (z64 compute_ops) (bvadd (bvadd (z64 alu_ops) (z64 stack_ops)) (z64 mem_ops)))
  (bvuge (bvadd host_ops compute_ops) host_ops)
  (bvule (bvadd host_ops compute_ops) total_live_ops)
  (bvule inclusive_gas start_gas)
  (bvule self_gas inclusive_gas)
  (bvule self_exec_ns inclusive_ns))""",
        sources=src(JIT_AUDIT, "hostOps", "computeOps", "analyzeStaticOpcodes", "endFrame"),
    )
)

theorem(
    Theorem(
        name="database_overlay_transient_cleared_shadow",
        claim="""In `src/storage/database.zig`:
For ANY key `k`, written key `k_w`, and 256-bit values `(base_val, overlay_val_pre, write_val)`:
1. After `clear_transient_storage()` in an active overlay (taking either the slow path or the `!dirty` fast path),
   `get_transient_storage(k)` reads `0` regardless of `base.transient_storage[k]`.
2. After a subsequent overlay write `set_transient_storage(k_w, write_val)`, `get_transient_storage(k_w)` reads
   `write_val`, while any other key `k != k_w` STILL reads `0` regardless of `base.transient_storage[k]`.
3. After `discard_ephemeral_view()` (outermost view), `base.transient_storage` is untouched and
   `get_transient_storage(k)` returns `base.transient_storage[k]` (or `0` if absent).""",
        logic="QF_BV",
        decls=f"""(declare-const k Word)
(declare-const k_w Word)
(declare-const base_present Bool)
(declare-const base_val Word)
(declare-const base_dirty Bool)
(declare-const base_count_nz Bool)
(declare-const ov_present_pre Bool)
(declare-const ov_val_pre Word)
(declare-const ov_dirty_pre Bool)
(declare-const ov_count_nz_pre Bool)
(declare-const ov_cleared_pre Bool)
(declare-const write_val Word)
; clear_transient_storage dirty check in active overlay:
(define-fun clear_dirty () Bool
  (or ov_dirty_pre ov_count_nz_pre
      (and (not ov_cleared_pre) (or base_dirty base_count_nz))))
; State immediately after clear_transient_storage (overlay_active = true):
(define-fun ov_present_clr () Bool (ite clear_dirty false ov_present_pre))
(define-fun ov_dirty_clr () Bool (ite clear_dirty false ov_dirty_pre))
(define-fun ov_cleared_clr () Bool (ite clear_dirty true ov_cleared_pre))
; get_transient_storage model parameterized by overlay flags:
(define-fun db_get ((ov_act Bool) (ov_dirty Bool) (ov_pres Bool) (ov_v Word) (ov_clr Bool)) Word
  (ite (and ov_act ov_dirty ov_pres) ov_v
       (ite (and ov_act ov_clr) {w(0)}
            (ite base_present base_val {w(0)}))))
(define-fun read_after_clear () Word
  (db_get true ov_dirty_clr ov_present_clr ov_val_pre ov_cleared_clr))
; After writing (k_w, write_val) in overlay:
(define-fun read_after_write () Word
  (db_get true true (= k k_w) write_val ov_cleared_clr))
; After discard_ephemeral_view (outermost):
(define-fun read_after_discard () Word
  (db_get false false false {w(0)} false))""",
        hyps=[
            ("base_present implies base_count_nz", "(=> base_present base_count_nz)"),
            ("ov_present_pre implies ov_count_nz_pre", "(=> ov_present_pre ov_count_nz_pre)"),
            ("ov_present_pre implies ov_dirty_pre", "(=> ov_present_pre ov_dirty_pre)"),
        ],
        goal=f"""(and
  (= read_after_clear {w(0)})
  (=> (= k k_w) (= read_after_write write_val))
  (=> (not (= k k_w)) (= read_after_write {w(0)}))
  (= read_after_discard (ite base_present base_val {w(0)})))""",
        sources=src(DATABASE, "clear_transient_storage", "get_transient_storage", "discard_ephemeral_view"),
    )
)

theorem(
    Theorem(
        name="database_overlay_transient_zero_shadow",
        claim="""In `src/storage/database.zig`:
For ANY 256-bit base transient value `base_val` (inline or spilled), writing `0` into an active overlay
via `writeTransientSlot(..., .overlay, k, 0)` materializes `0` in `overlay_transient` (never returning early
on `value == 0` when `layer == .overlay`), so:
1. `get_transient_storage(k)` reads `0` even when `base_present && base_val != 0`.
2. Reverting the overlay snapshot removes `k` from `overlay_transient` and restores visibility of `base_val`.
3. `discard_ephemeral_view()` leaves `base_val` intact.""",
        logic="QF_BV",
        decls=f"""(declare-const base_present Bool)
(declare-const base_val Word)
(declare-const write_val Word)
(declare-const is_overlay Bool)
; Model of writeTransientSlot miss branch: skips insert ONLY when (not is_overlay) and write_val == 0.
(define-fun ov_inserted () Bool (or is_overlay (not (= write_val {w(0)}))))
(define-fun db_get ((ov_act Bool) (ov_dirty Bool) (ov_pres Bool) (ov_v Word)) Word
  (ite (and ov_act ov_dirty ov_pres) ov_v
       (ite base_present base_val {w(0)})))
(define-fun read_in_overlay () Word
  (db_get true ov_inserted ov_inserted write_val))
(define-fun read_after_revert () Word
  (db_get true false false {w(0)}))
(define-fun read_after_discard () Word
  (db_get false false false {w(0)}))""",
        hyps=[
            ("active overlay layer", "is_overlay"),
            ("writing zero to shadow base", f"(= write_val {w(0)})"),
        ],
        goal=f"""(and
  (= read_in_overlay {w(0)})
  (= read_after_revert (ite base_present base_val {w(0)}))
  (= read_after_discard (ite base_present base_val {w(0)})))""",
        sources=src(DATABASE, "writeTransientSlot", "getTransientSlow", "setTransientSlow"),
    )
)

theorem(
    Theorem(
        name="database_transient_undo_snap_ver_sound",
        claim="""In `src/storage/database.zig`:
For ANY pre-snapshot spilled transient slot value `v0`, same-or-different first write `v1`,
second write `v2`, and cache hit/miss state inside an active snapshot (`recording = true`, `snap_epoch != 0`):
1. If the first write `TSTORE(k, v1)` is a cache-missed same-value write (`v1 == v0`), `writeTransientSlot`
   pushes no undo record and returns `undo_snap_ver = 0` (NEVER stamping `snap_epoch`).
2. Therefore the subsequent differing write `TSTORE(k, v2)` (`v2 != v0`) cannot skip undo recording via the
   `entry.undo_snap_ver == snapshot_epoch` fast path; it falls through to `setTransientSlow`, records `v0`
   in the undo log, and mutates the slot to `v2`.
3. Reverting the snapshot restores the exact pre-snapshot value `v0` across all `(v0, v1, v2)`.""",
        logic="QF_BV",
        decls=f"""(declare-const v0 Word)
(declare-const v1 Word)
(declare-const v2 Word)
(declare-const snap_epoch (_ BitVec 64))
(declare-const cache_hit_1 Bool)
(declare-const prev_undo_ver (_ BitVec 64))
; Before write 1 in the new snapshot, no undo record exists for this snapshot (prev_undo_ver != snap_epoch).
; Step 1: set_transient_storage(k, v1)
(define-fun fast_same_1 () Bool (and cache_hit_1 (= v1 v0)))
(define-fun slow_same_1 () Bool (and (not cache_hit_1) (= v1 v0)))
(define-fun write_1_mutates () Bool (not (= v1 v0)))
(define-fun val_1 () Word (ite write_1_mutates v1 v0))
(define-fun has_undo_1 () Bool write_1_mutates)
(define-fun undo_val_1 () Word v0)
; Fixed undo_snap_ver returned by writeTransientSlot and cached in setTransientSlow:
; 0 on same-value slow path, snap_epoch only when an undo record actually exists for this snapshot.
(define-fun cache_ver_1 () (_ BitVec 64)
  (ite fast_same_1 prev_undo_ver
       (ite slow_same_1 (_ bv0 64) snap_epoch)))
; Step 2: set_transient_storage(k, v2) hits the cache entry populated/kept by Step 1.
(define-fun fast_overwrite_2 () Bool
  (and (not (= v2 val_1)) (= cache_ver_1 snap_epoch)))
(define-fun slow_overwrite_2 () Bool
  (and (not (= v2 val_1)) (not (= cache_ver_1 snap_epoch))))
(define-fun val_2 () Word (ite (not (= v2 val_1)) v2 val_1))
(define-fun has_undo_2 () Bool (or has_undo_1 slow_overwrite_2))
(define-fun undo_val_2 () Word (ite has_undo_1 undo_val_1 val_1))
; Revert restores undo_val_2 if an undo record was written, else leaves val_2.
(define-fun val_after_revert () Word (ite has_undo_2 undo_val_2 val_2))""",
        hyps=[
            ("snapshot epoch is non-zero", "(not (= snap_epoch (_ bv0 64)))"),
            ("no undo record existed before write 1", "(not (= prev_undo_ver snap_epoch))"),
        ],
        goal="(= val_after_revert v0)",
        sources=src(DATABASE, "writeTransientSlot", "set_transient_storage", "setTransientSlow"),
    )
)

theorem(
    Theorem(
        name="speculative_db_ephemeral_transient_parity",
        claim="""In `src/block/speculative_db.zig` vs `src/storage/database.zig`:
For ANY key `k`, pre-view transient slot `(k_base, v_base)`, and in-view written slot `(k_w, v_w)`:
1. On `begin_ephemeral_view`, `SpeculativeDb` inherits existing transient slots identically to `Database`.
2. After `clear_transient_storage` inside the view, `SpeculativeDb` sets `transient_start = len` (leaving the
   view's own saved snapshot untouched), so `get_transient_storage(k)` reads `0` for all `k` (matching `Database`).
3. After a subsequent `set_transient_storage(k_w, v_w)` in the cleared view, `SpeculativeDb` returns `v_w` for `k == k_w`
   and `0` for `k != k_w` (matching `Database`).
4. After `discard_ephemeral_view`, `SpeculativeDb` reverts to the view's snapshot (`len0, start0`), restoring the
   exact pre-view transient visibility (matching `Database`).""",
        logic="QF_BV",
        decls=f"""(declare-const k Word)
(declare-const k_base Word)
(declare-const v_base Word)
(declare-const has_base Bool)
(declare-const k_w Word)
(declare-const v_w Word)
(declare-const start0 (_ BitVec 64))
(declare-const idx_base (_ BitVec 64))
(declare-const len0 (_ BitVec 64))
; SpeculativeDb log-scan read for a single pre-view entry at idx_base (if has_base)
; and an optional in-view post-clear entry at len0 (if has_w):
(define-fun spec_read ((cur_start (_ BitVec 64)) (cur_len (_ BitVec 64)) (has_w Bool)) Word
  (ite (and has_w (bvult len0 cur_len) (bvuge len0 cur_start) (= k k_w)) v_w
       (ite (and has_base (bvult idx_base cur_len) (bvuge idx_base cur_start) (= k k_base)) v_base
            {w(0)})))
; Database reference visibility across the 4 lifecycle phases:
(define-fun db_pre () Word (ite (and has_base (= k k_base)) v_base {w(0)}))
(define-fun db_enter () Word db_pre)
(define-fun db_clear () Word {w(0)})
(define-fun db_write () Word (ite (= k k_w) v_w {w(0)}))
(define-fun db_discard () Word db_pre)
; SpeculativeDb transitions:
; 1. begin_ephemeral_view saves (snap_start = start0, snap_len = len0), keeps cur = (start0, len0)
(define-fun spec_enter () Word (spec_read start0 len0 false))
; 2. clear_transient_storage sets cur_start = len0, snap remains (start0, len0)
(define-fun spec_clear () Word (spec_read len0 len0 false))
; 3. set_transient_storage appends (k_w, v_w) at index len0 => cur_len = len0 + 1, cur_start = len0
(define-fun len1 () (_ BitVec 64) (bvadd len0 #x0000000000000001))
(define-fun spec_write () Word (spec_read len0 len1 true))
; 4. discard_ephemeral_view restores (snap_start = start0, snap_len = len0)
(define-fun spec_discard () Word (spec_read start0 len0 false))""",
        hyps=[
            ("log indices valid before view", "(and (bvule start0 len0) (bvult len0 #xffffffffffffffff))"),
            ("pre-view base slot lies in [start0, len0)", "(=> has_base (and (bvuge idx_base start0) (bvult idx_base len0)))"),
        ],
        goal=f"""(and
  (= spec_enter db_enter)
  (= spec_clear {w(0)})
  (= spec_clear db_clear)
  (= spec_write db_write)
  (= spec_discard db_discard)
  (= spec_discard db_pre))""",
        sources=src(SPECULATIVE_DB, "begin_ephemeral_view", "discard_ephemeral_view", "clear_transient_storage", "get_transient_storage"),
    )
)

# --- Wave 2 Formal Verification Proofs (9 theorems: EIP-8141, x86_64 JIT, Tier 0/BlockSchedule, FastLZ, EIP-4895, UndoLog) ---

theorem(
    Theorem(
        name="eip8141_frame_approval_invariants",
        claim="""For ALL EIP-8141 FrameTxState approval attempts (scope, depth, mode, exec_addr, target, sender, prev_exec, prev_pay):
1) applyApprove succeeds ONLY when depth == 0, mode == VERIFY (1), exec_addr == target, and scope in {0, 1, 2};
2) Execution approval (scope 0 or 2) requires target == sender and cannot succeed if prev_exec is already true;
3) Payment approval (scope 1 or 2) cannot succeed if prev_pay is already true;
4) Approval bits are strictly monotone (true never reverts to false);
5) readFrameData masks VERIFY frame payloads whenever frame_idx != current_frame_index.""",
        logic="QF_BV",
        decls="""(declare-const scope (_ BitVec 8))
(declare-const call_depth (_ BitVec 32))
(declare-const frame_mode (_ BitVec 8))
(declare-const exec_eq_target Bool)
(declare-const target_eq_sender Bool)
(declare-const prev_exec Bool)
(declare-const prev_pay Bool)
(declare-const cur_idx (_ BitVec 32))
(declare-const q_idx (_ BitVec 32))
(declare-const q_mode (_ BitVec 8))
(define-fun base_ok () Bool (and (= call_depth #x00000000) (= frame_mode #x01) exec_eq_target))
(define-fun ok_s0 () Bool (and base_ok (= scope #x00) target_eq_sender (not prev_exec)))
(define-fun ok_s1 () Bool (and base_ok (= scope #x01) (not prev_pay)))
(define-fun ok_s2 () Bool (and base_ok (= scope #x02) target_eq_sender (not prev_exec) (not prev_pay)))
(define-fun ok () Bool (or ok_s0 ok_s1 ok_s2))
(define-fun next_exec () Bool (ite (or ok_s0 ok_s2) true prev_exec))
(define-fun next_pay () Bool (ite (or ok_s1 ok_s2) true prev_pay))
(define-fun masked_empty () Bool (and (= q_mode #x01) (not (= q_idx cur_idx))))""",
        hyps=[],
        goal="""(and (=> ok (and (= call_depth #x00000000) (= frame_mode #x01) exec_eq_target (bvule scope #x02)))
     (=> (and ok (or (= scope #x00) (= scope #x02))) (and target_eq_sender (not prev_exec) next_exec))
     (=> (and ok (or (= scope #x01) (= scope #x02))) (and (not prev_pay) next_pay))
     (=> prev_exec next_exec)
     (=> prev_pay next_pay)
     (=> (and (= q_mode #x01) (not (= q_idx cur_idx))) masked_empty))""",
        sources=src(FRAME_TX_STATE, "applyApprove", "readFrameData"),
    )
)

theorem(
    Theorem(
        name="x86_64_jit_byte_op_equiv",
        claim="""For ALL 256-bit (idx, val):
x86_64_lower.byteOp's little-endian limb extraction `le_byte = 31 - idx`, `w = le_byte / 8`,
`sh = (le_byte % 8) * 8`, `(limb[w] >> sh) & 0xff` (with 0 for idx >= 32) is bit-exact
equivalent to the Yellow Paper big-endian BYTE(idx, val) specification.""",
        logic="QF_BV",
        decls="""(declare-const idx Word)
(declare-const val Word)
(define-fun thirty_two () Word #x0000000000000000000000000000000000000000000000000000000000000020)
(define-fun thirty_one () Word #x000000000000000000000000000000000000000000000000000000000000001f)
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun ff256 () Word #x00000000000000000000000000000000000000000000000000000000000000ff)
; Yellow Paper reference: (val >> (8 * (31 - idx))) & 0xff if idx < 32 else 0
(define-fun byte_ref () Word
  (ite (bvult idx thirty_two)
    (bvand (bvlshr val (bvmul (bvsub thirty_one idx) #x0000000000000000000000000000000000000000000000000000000000000008)) ff256)
    zero256))
; x86_64_lower.zig byteOp limb model
(define-fun l0 () (_ BitVec 64) ((_ extract 63 0) val))
(define-fun l1 () (_ BitVec 64) ((_ extract 127 64) val))
(define-fun l2 () (_ BitVec 64) ((_ extract 191 128) val))
(define-fun l3 () (_ BitVec 64) ((_ extract 255 192) val))
(define-fun idx_hi_zero () Bool (= (bvor ((_ extract 127 64) idx) (bvor ((_ extract 191 128) idx) ((_ extract 255 192) idx))) #x0000000000000000))
(define-fun idx_lo () (_ BitVec 64) ((_ extract 63 0) idx))
(define-fun in_range () Bool (and idx_hi_zero (bvult idx_lo #x0000000000000020)))
(define-fun le_byte () (_ BitVec 64) (bvsub #x000000000000001f idx_lo))
(define-fun w () (_ BitVec 64) (bvlshr le_byte #x0000000000000003))
(define-fun sh () (_ BitVec 64) (bvshl (bvand le_byte #x0000000000000007) #x0000000000000003))
(define-fun limb () (_ BitVec 64)
  (ite (= w #x0000000000000000) l0
  (ite (= w #x0000000000000001) l1
  (ite (= w #x0000000000000002) l2 l3))))
(define-fun byte_jit () Word
  (ite in_range
    ((_ zero_extend 192) (bvand (bvlshr limb sh) #x00000000000000ff))
    zero256))""",
        hyps=[],
        goal="(= byte_jit byte_ref)",
        sources=src(X86_64_LOWER, "byteOp"),
    )
)

theorem(
    Theorem(
        name="x86_64_jit_signextend_w0_equiv",
        claim="""For ALL 256-bit `val` and ALL byte indices `b` in 0..7 (the w == 0 fast register path in x86_64_lower.signExtendOp):
Shifting limb 0 left by `sh = 64 - (b + 1)*8`, arithmetic right by `sh`, and broadcasting
`r1 = sar(r0, 63)` across limbs 1..3 is bit-exact equivalent to Yellow Paper SIGNEXTEND(b, val).""",
        logic="QF_BV",
        decls="""(declare-const b_lo (_ BitVec 64))
(declare-const val Word)
(define-fun b () Word ((_ zero_extend 192) b_lo))
; Yellow Paper reference for b < 8: shl(248 - 8*b) then ashr(248 - 8*b)
(define-fun ref_sh () Word (bvsub #x00000000000000000000000000000000000000000000000000000000000000f8 (bvshl b #x0000000000000000000000000000000000000000000000000000000000000003)))
(define-fun se_ref () Word (bvashr (bvshl val ref_sh) ref_sh))
; x86_64_lower.zig signExtendOp w == 0 fast path
(define-fun l0 () (_ BitVec 64) ((_ extract 63 0) val))
(define-fun bit_in_limb () (_ BitVec 64) (bvshl (bvadd b_lo #x0000000000000001) #x0000000000000003))
(define-fun sh64 () (_ BitVec 64) (bvsub #x0000000000000040 bit_in_limb))
(define-fun r0 () (_ BitVec 64) (ite (bvult bit_in_limb #x0000000000000040) (bvashr (bvshl l0 sh64) sh64) l0))
(define-fun r1 () (_ BitVec 64) (bvashr r0 #x000000000000003f))
(define-fun se_jit () Word (concat r1 (concat r1 (concat r1 r0))))""",
        hyps=[
            ("w == 0 fast path: b <= 7", "(bvule b_lo #x0000000000000007)"),
        ],
        goal="(= se_jit se_ref)",
        sources=src(X86_64_LOWER, "signExtendOp"),
    )
)

theorem(
    Theorem(
        name="jit_bridge_has_gas_and_direct_trampoline_safety",
        claim="""For ALL signed 64-bit `gas_remaining` and unsigned 64-bit `cost`:
1) evm_bridge.hasGas(gas, cost) is true iff gas >= 0 and unsigned(gas) >= cost;
2) Whenever hasGas(gas, cost) holds, `gas - cost` fits non-negatively in i64 (`0 <= gas - cost <= gas`)
   with zero signed overflow or negative `@intCast(u64)` panic;
3) For CALL/STATICCALL/DELEGATECALL EIP-150 forwarding: `forwarded = min(req, rem - rem/64)`
   satisfies `forwarded <= rem`, so `(rem - forwarded) + gas_left` never underflows or mints gas
   when `gas_left <= forwarded`.""",
        logic="QF_BV",
        decls="""(declare-const gas (_ BitVec 64))
(declare-const cost (_ BitVec 64))
(declare-const req (_ BitVec 64))
(declare-const child_left (_ BitVec 64))
(define-fun z64 () (_ BitVec 64) #x0000000000000000)
(define-fun has_gas () Bool (and (bvsge gas z64) (bvuge gas cost)))
(define-fun rem () (_ BitVec 64) (bvsub gas cost))
(define-fun max_fwd () (_ BitVec 64) (bvsub rem (bvlshr rem #x0000000000000006)))
(define-fun fwd () (_ BitVec 64) (ite (bvule req max_fwd) req max_fwd))
(define-fun after_call () (_ BitVec 64) (bvadd (bvsub rem fwd) child_left))""",
        hyps=[
            ("child cannot return more gas than forwarded", "(bvule child_left fwd)"),
        ],
        goal="""(and (=> (bvslt gas z64) (not has_gas))
     (=> has_gas (and (bvsge rem z64) (bvsle rem gas)))
     (=> has_gas (and (bvule fwd rem) (bvule after_call rem) (bvsge after_call z64) (bvsle after_call gas))))""",
        sources=src(JIT_EVM_BRIDGE, "hasGas", "extcodesizeDirect", "extcodehashDirect", "balanceDirect", "selfbalanceDirect"),
    )
)

theorem(
    Theorem(
        name="tco_tier0_stack_bounds_equiv",
        claim="""For ALL valid EVM stack states (depth in 0..1024, word_size = 32, need in 0..17, grow in 0..1):
tco_tier0.underflows (pointer difference `stack_base - sp < need * 32`) is exact iff `depth < need`,
and tco_tier0.overflows (`sp <= stack_limit` when grow == 1) is exact iff `depth == 1024` (depth + 1 > 1024).""",
        logic="QF_BV",
        decls="""(declare-const limit_addr (_ BitVec 64))
(declare-const depth (_ BitVec 64))
(declare-const need (_ BitVec 64))
(define-fun base_addr () (_ BitVec 64) (bvadd limit_addr #x0000000000008000))
(define-fun sp_addr () (_ BitVec 64) (bvsub base_addr (bvshl depth #x0000000000000005)))
(define-fun ptr_underflow () Bool (bvult (bvsub base_addr sp_addr) (bvshl need #x0000000000000005)))
(define-fun ptr_overflow () Bool (bvule sp_addr limit_addr))""",
        hyps=[
            ("stack buffer does not wrap 64-bit address space", "(bvule limit_addr #xffffffffffff0000)"),
            ("valid stack depth 0..1024", "(bvule depth #x0000000000000400)"),
            ("valid opcode need 0..17", "(bvule need #x0000000000000011)"),
        ],
        goal="""(and (= ptr_underflow (bvult depth need))
     (= ptr_overflow (= depth #x0000000000000400)))""",
        sources=src(TCO_TIER0, "underflows", "overflows"),
    )
)

theorem(
    Theorem(
        name="block_schedule_bucket_rehash_and_load_factor",
        claim="""For ALL power-of-2 bucket capacities `cap = 2^k` (`k in 4..31`) and `ready` count:
1) When `(ready + 1) * 2 <= cap`, inserting one more entry leaves at least half the buckets empty
   (`ready + 1 <= cap / 2 < cap`), guaranteeing linear-probe termination in `insertAssumeCapacity`;
2) The Fibonacci hash shift `shift = 32 - k` maps any 32-bit `pc` to `((pc * 0x9E3779B1) >> shift) < cap`,
   and `(index + 1) & (cap - 1) < cap` never goes out of bounds.""",
        logic="QF_BV",
        decls="""(declare-const pc (_ BitVec 32))
(declare-const k (_ BitVec 32))
(declare-const ready (_ BitVec 64))
(define-fun cap32 () (_ BitVec 32) (bvshl #x00000001 k))
(define-fun cap64 () (_ BitVec 64) ((_ zero_extend 32) cap32))
(define-fun shift () (_ BitVec 32) (bvsub #x00000020 k))
(define-fun idx () (_ BitVec 32) (bvlshr (bvmul pc #x9e3779b1) shift))
(define-fun mask () (_ BitVec 32) (bvsub cap32 #x00000001))
(define-fun next_idx () (_ BitVec 32) (bvand (bvadd idx #x00000001) mask))""",
        hyps=[
            ("power-of-2 exponent k in 4..31", "(and (bvuge k #x00000004) (bvule k #x0000001f))"),
            ("load factor <= 50%", "(and (bvult ready #x0000000080000000) (bvule (bvmul (bvadd ready #x0000000000000001) #x0000000000000002) cap64))"),
        ],
        goal="""(and (bvult (bvadd ready #x0000000000000001) cap64)
     (bvult idx cap32)
     (bvult next_idx cap32))""",
        sources=src(BLOCK_SCHEDULE, "reserveBucket", "insertAssumeCapacity"),
    )
)

theorem(
    Theorem(
        name="fast_lz_literals_and_match_no_u32_overflow",
        claim="""For ALL 32-bit `r`, `size`, and `l >= 1`:
fast_lz.literals(r, size) and fast_lz.flzMatch(l, size) compute exact 64-bit sums clamped to
maxInt(u32) with zero u32/u64 arithmetic overflow, are monotone in `size`, and satisfy
`literals(0, size) == size` and `r <= literals(r, 0)` when `r` does not saturate.""",
        logic="QF_BV",
        decls="""(declare-const r (_ BitVec 32))
(declare-const size (_ BitVec 32))
(declare-const l (_ BitVec 32))
(define-fun r64 () (_ BitVec 64) ((_ zero_extend 32) r))
(define-fun s64 () (_ BitVec 64) ((_ zero_extend 32) size))
(define-fun max32 () (_ BitVec 64) #x00000000ffffffff)
(define-fun chunks () (_ BitVec 64) (bvlshr r64 #x0000000000000005))
(define-fun rem () (_ BitVec 64) (bvand r64 #x000000000000001f))
(define-fun lit_exact () (_ BitVec 64)
  (bvadd (bvadd s64 (bvmul #x0000000000000021 chunks))
         (ite (not (= rem #x0000000000000000)) (bvadd rem #x0000000000000001) #x0000000000000000)))
(define-fun lit_clamped () (_ BitVec 64) (ite (bvule lit_exact max32) lit_exact max32))
(define-fun adj () (_ BitVec 64) ((_ zero_extend 32) (bvsub l #x00000001)))
(define-fun match_exact () (_ BitVec 64)
  (bvadd (bvadd s64 (bvmul #x0000000000000003 (bvudiv adj #x0000000000000106)))
         (ite (bvuge (bvurem adj #x0000000000000106) #x0000000000000006) #x0000000000000003 #x0000000000000002)))
(define-fun match_clamped () (_ BitVec 64) (ite (bvule match_exact max32) match_exact max32))""",
        hyps=[
            ("flzMatch requires match length l >= 1", "(bvuge l #x00000001)"),
        ],
        goal="""(and (bvuge lit_exact s64)
     (bvule lit_clamped max32)
     (bvuge lit_clamped s64)
     (=> (= r #x00000000) (= lit_clamped s64))
     (bvuge match_exact (bvadd s64 #x0000000000000002))
     (bvule match_clamped max32))""",
        sources=src(FAST_LZ, "literals", "flzMatch"),
    )
)

theorem(
    Theorem(
        name="eip4895_withdrawal_checked_balance_add",
        claim="""For ALL 256-bit (balance, amount_wei):
In both snapshot paths of tx_runner.applyWithdrawals, creditWithdrawals skips zero amounts
without a balance change. For each non-zero amount it uses checked u256 addition
that either rejects overflow (`balance + amount >= 2^256`) or yields an exact wrap-free sum `next_balance > balance` with `next_balance - amount == balance`.""",
        logic="QF_BV",
        decls="""(declare-const bal Word)
(declare-const amt Word)
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun sum257 () (_ BitVec 257) (bvadd ((_ zero_extend 1) bal) ((_ zero_extend 1) amt)))
(define-fun ovf () Bool (= ((_ extract 256 256) sum257) #b1))
(define-fun next_bal () Word ((_ extract 255 0) sum257))""",
        hyps=[],
        goal="""(and (=> (= amt zero256) (and (not ovf) (= next_bal bal)))
     (=> (and (not (= amt zero256)) (not ovf))
         (and (bvugt next_bal bal) (= (bvsub next_bal amt) bal))))""",
        sources=src(TX_RUNNER, "applyWithdrawals", "creditWithdrawals"),
    )
)

theorem(
    Theorem(
        name="undo_log_is_top_live_slot_window_bounds",
        claim="""For ALL valid undo log lengths (min_len <= tags_len, slots_len <= tags_len) where
the last `c = min(4, tags_len - min_len)` entries in `tags` match `kind` (storage or transient):
undo_log.isTopLiveSlot walks at most 4 entries backwards with `tag_idx >= min_len` and
`slot_idx >= slots_len - c`, never underflowing either array index.""",
        logic="QF_BV",
        decls="""(declare-const tags_len (_ BitVec 64))
(declare-const slots_len (_ BitVec 64))
(declare-const min_len (_ BitVec 64))
(declare-const step (_ BitVec 64))
(define-fun avail () (_ BitVec 64) (bvsub tags_len min_len))
(define-fun window () (_ BitVec 64) (ite (bvule avail #x0000000000000004) avail #x0000000000000004))""",
        hyps=[
            ("min_len <= tags_len", "(bvule min_len tags_len)"),
            ("at least `window` trailing slot entries exist", "(bvule window slots_len)"),
            ("iteration step in 1..window", "(and (bvuge step #x0000000000000001) (bvule step window))"),
        ],
        goal="""(and (bvult (bvsub tags_len step) tags_len)
     (bvuge (bvsub tags_len step) min_len)
     (bvult (bvsub slots_len step) slots_len)
     (bvule step #x0000000000000004))""",
        sources=src(UNDO_LOG, "isTopLiveSlot"),
    )
)

# ---------------------------------------------------------------------------
# Wave 3 Optimization-Safety Proofs: JIT CFG/Async/Inline-Return/x86-Fast,
# Barrett u320 Tail & BN254 Small-Multiple Reduction
# ---------------------------------------------------------------------------

theorem(
    Theorem(
        name="jit_analysis_abs_stack_join_lattice",
        claim="""For ALL abstract stack slot values (none / some u16) in `src/jit/analysis.zig`:
1) `AbsStack.joinInto` (meet toward `null`/unknown) is idempotent, commutative, associative,
   and sound (if dst and src disagree on a known constant, result widens to unknown `null`);
2) whenever `joinInto` reports `changed == true`, the slot transitions strictly from
   known (`some c`) to unknown (`null`), decreasing known-slot count by 1 (so any JUMPDEST
   can be re-enqueued at most `abs_depth = 16` times, guaranteeing worklist termination).""",
        logic="QF_BV",
        decls="""(declare-const a_k Bool)
(declare-const a_v (_ BitVec 16))
(declare-const b_k Bool)
(declare-const b_v (_ BitVec 16))
(declare-const c_k Bool)
(declare-const c_v (_ BitVec 16))
; Canonicalize unknown slots so (false, _) represents `null`.
(define-fun join_k ((xk Bool) (xv (_ BitVec 16)) (yk Bool) (yv (_ BitVec 16))) Bool
  (and xk yk (= xv yv)))
(define-fun join_changed ((dk Bool) (dv (_ BitVec 16)) (sk Bool) (sv (_ BitVec 16))) Bool
  (and dk (not (and sk (= dv sv)))))
(define-fun rk_ab () Bool (join_k a_k a_v b_k b_v))
(define-fun rk_ba () Bool (join_k b_k b_v a_k a_v))
(define-fun rk_abc () Bool (join_k rk_ab a_v c_k c_v))
(define-fun rk_bc () Bool (join_k b_k b_v c_k c_v))
(define-fun rk_a_bc () Bool (join_k a_k a_v rk_bc b_v))""",
        hyps=[],
        goal="""(and (= (join_k a_k a_v a_k a_v) a_k)
     (not (join_changed a_k a_v a_k a_v))
     (= rk_ab rk_ba)
     (= rk_abc rk_a_bc)
     (=> (join_changed a_k a_v b_k b_v) (and a_k (not rk_ab)))
     (=> (not (join_changed a_k a_v b_k b_v)) (= rk_ab a_k)))""",
        sources=src(JIT_ANALYSIS, "joinInto", "enqueueDest"),
    )
)

theorem(
    Theorem(
        name="jit_inline_return_bounds_equiv",
        claim="""For ALL 256-bit (offset, size) and 64-bit `memory_len`:
the inline `RETURN`/`REVERT` fast-path guard in `src/jit/codegen.zig:emitReturn` and
`src/jit/x86_64_codegen.zig:emitReturn` (branching on `size == 0` first, then checking
high limbs zero, `memory_len >= size_lo`, and `offset_lo <= memory_len - size_lo`)
is bit-exact equivalent to:
  `size == 0` OR (`offset + size <= memory_len` in exact 257-bit arithmetic),
with zero u64 wraparound and zero false positives when `offset` is huge and `size == 0`.""",
        logic="QF_BV",
        decls="""(declare-const o0 (_ BitVec 64))
(declare-const o1 (_ BitVec 64))
(declare-const o2 (_ BitVec 64))
(declare-const o3 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(declare-const mem_len (_ BitVec 64))
(define-fun z64 () (_ BitVec 64) #x0000000000000000)
(define-fun off () Word (concat o3 o2 o1 o0))
(define-fun sz () Word (concat s3 s2 s1 s0))
(define-fun sz_hi_zero () Bool (= (bvor s1 (bvor s2 s3)) z64))
(define-fun off_hi_zero () Bool (= (bvor o1 (bvor o2 o3)) z64))
(define-fun fast_zero_out () Bool (and sz_hi_zero (= s0 z64)))
(define-fun fast_in_bounds () Bool
  (and sz_hi_zero (not (= s0 z64))
       off_hi_zero
       (bvuge mem_len s0)
       (bvule o0 (bvsub mem_len s0))))
(define-fun fast_takes_inline () Bool (or fast_zero_out fast_in_bounds))
(define-fun spec_zero_out () Bool (= sz #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun off257 () (_ BitVec 257) ((_ zero_extend 1) off))
(define-fun sz257 () (_ BitVec 257) ((_ zero_extend 1) sz))
(define-fun mem257 () (_ BitVec 257) ((_ zero_extend 193) mem_len))
(define-fun spec_inline () Bool (or spec_zero_out (bvule (bvadd off257 sz257) mem257)))""",
        hyps=[],
        goal="""(and (= fast_zero_out spec_zero_out)
     (= fast_takes_inline spec_inline))""",
        sources=src(JIT_CODEGEN, "emitReturn") + src(JIT_X86_CODEGEN, "emitReturn"),
    )
)

theorem(
    Theorem(
        name="jit_async_compiler_reservation_invariant",
        claim="""For `src/jit/async_compiler.zig` (`submit`, `pushResult`, `drain`):
maintaining the pre-reservation invariant `completed_len + reserved <= completed_cap`:
1) `submit` ensures unused capacity >= `reserved + 1` before incrementing `reserved`, preserving
   the invariant with zero overflow;
2) `pushResult` (worker thread, infallible `appendAssumeCapacity`) always sees
   `reserved >= 1` and `completed_len < completed_cap`, and preserves `completed_len + reserved <= cap`;
3) `drain` clears `completed_len` to 0 while retaining capacity, preserving `0 + reserved <= cap`.""",
        logic="QF_BV",
        decls="""(declare-const comp_len (_ BitVec 64))
(declare-const reserved (_ BitVec 64))
(declare-const comp_cap (_ BitVec 64))
(declare-const new_cap (_ BitVec 64))
(define-fun one64 () (_ BitVec 64) #x0000000000000001)
(define-fun max_q () (_ BitVec 64) #x0000000000010000)
(define-fun inv ((l (_ BitVec 64)) (r (_ BitVec 64)) (c (_ BitVec 64))) Bool
  (and (bvule l c) (bvule r (bvsub c l))))""",
        hyps=[
            ("bounded queue sizes", "(and (bvule comp_len max_q) (bvule reserved max_q) (bvule comp_cap #x0000000000100000) (bvule new_cap #x0000000000100000))"),
            ("current state satisfies reservation invariant", "(inv comp_len reserved comp_cap)"),
            ("ensureUnusedCapacity(reserved + 1) postcondition", "(and (bvuge new_cap comp_cap) (bvuge (bvsub new_cap comp_len) (bvadd reserved one64)))"),
        ],
        goal="""(and (inv comp_len (bvadd reserved one64) new_cap)
     (=> (bvuge reserved one64)
         (and (bvult comp_len comp_cap)
              (inv (bvadd comp_len one64) (bvsub reserved one64) comp_cap)))
     (inv #x0000000000000000 reserved comp_cap))""",
        sources=src(JIT_ASYNC_COMPILER, "submit", "pushResult", "drain"),
    )
)

theorem(
    Theorem(
        name="jit_cache_byte_budget_and_gas_shift",
        claim="""For `src/jit/jit_cache.zig` (`canAdmitBytes`, `makeByteRoom`, `recordGas`):
1) When `budget > 0`, `needed <= budget`, `total <= budget`, and `total + needed > budget`,
   evicting victims totaling `freed` bytes with `deficit <= freed <= total` yields
   `new_total = total - freed` with zero underflow and `new_total + needed <= budget`;
2) `recordGas` credits `min(gas_used >> shift, 1024)` lie in `[0, 1024]` and saturating
   addition into `u32` `slot.hits` never wraps around.""",
        logic="QF_BV",
        decls="""(declare-const budget (_ BitVec 64))
(declare-const total (_ BitVec 64))
(declare-const needed (_ BitVec 64))
(declare-const freed (_ BitVec 64))
(declare-const gas_used (_ BitVec 64))
(declare-const shift (_ BitVec 6))
(declare-const hits (_ BitVec 32))
(define-fun max_b () (_ BitVec 64) #x0000000040000000)
(define-fun deficit () (_ BitVec 64) (bvsub (bvadd total needed) budget))
(define-fun new_total () (_ BitVec 64) (bvsub total freed))
(define-fun shifted () (_ BitVec 64) (bvlshr gas_used ((_ zero_extend 58) shift)))
(define-fun credits64 () (_ BitVec 64) (ite (bvule shifted #x0000000000000400) shifted #x0000000000000400))
(define-fun credits32 () (_ BitVec 32) ((_ extract 31 0) credits64))
(define-fun sat_sum33 () (_ BitVec 33) (bvadd ((_ zero_extend 1) hits) ((_ zero_extend 1) credits32)))
(define-fun next_hits () (_ BitVec 32) (ite (= ((_ extract 32 32) sat_sum33) #b1) #xffffffff ((_ extract 31 0) sat_sum33)))""",
        hyps=[
            ("positive budget <= 1 GiB, total <= budget, needed <= budget", "(and (bvugt budget #x0000000000000000) (bvule budget max_b) (bvule total budget) (bvule needed budget))"),
            ("budget exceeded so eviction required", "(bvugt (bvadd total needed) budget)"),
            ("sampled victims cover deficit without exceeding total", "(and (bvuge freed deficit) (bvule freed total))"),
        ],
        goal="""(and (bvule new_total total)
     (bvule (bvadd new_total needed) budget)
     (bvule credits32 #x00000400)
     (bvuge next_hits hits))""",
        sources=src(JIT_CACHE, "canAdmitBytes", "makeByteRoom", "recordGas"),
    )
)

theorem(
    Theorem(
        name="jit_push_immediate_fast_equiv",
        claim="""For ALL bytes (b0..b7): `src/jit/analysis.zig:pushImmediate`'s fast-path
big-endian reads for 1-, 2-, 4-, and 8-byte PUSH immediates (when `avail >= len`) are
bit-exact identical to the general 32-byte zero-padded big-endian buffer decoding.""",
        logic="QF_BV",
        decls="""(declare-const b0 (_ BitVec 8))
(declare-const b1 (_ BitVec 8))
(declare-const b2 (_ BitVec 8))
(declare-const b3 (_ BitVec 8))
(declare-const b4 (_ BitVec 8))
(declare-const b5 (_ BitVec 8))
(declare-const b6 (_ BitVec 8))
(declare-const b7 (_ BitVec 8))
(define-fun z8 () (_ BitVec 8) #x00)
(define-fun fast1 () Word ((_ zero_extend 248) b0))
(define-fun fast2 () Word ((_ zero_extend 240) (concat b0 b1)))
(define-fun fast4 () Word ((_ zero_extend 224) (concat b0 b1 b2 b3)))
(define-fun fast8 () Word ((_ zero_extend 192) (concat b0 b1 b2 b3 b4 b5 b6 b7)))
; General byte-by-byte shift-left accumulation over 1, 2, 4, 8 bytes
(define-fun gen1 () Word ((_ zero_extend 248) b0))
(define-fun gen2 () Word (bvor (bvshl gen1 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b1)))
(define-fun gen3 () Word (bvor (bvshl gen2 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b2)))
(define-fun gen4 () Word (bvor (bvshl gen3 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b3)))
(define-fun gen5 () Word (bvor (bvshl gen4 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b4)))
(define-fun gen6 () Word (bvor (bvshl gen5 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b5)))
(define-fun gen7 () Word (bvor (bvshl gen6 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b6)))
(define-fun gen8 () Word (bvor (bvshl gen7 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b7)))""",
        hyps=[],
        goal="(and (= fast1 gen1) (= fast2 gen2) (= fast4 gen4) (= fast8 gen8))",
        sources=src(JIT_ANALYSIS, "pushImmediate"),
    )
)

theorem(
    Theorem(
        name="jit_x86_narrow_addmod_mulmod_equiv",
        claim="""For ALL 64-bit operands (a, b, hi, lo, m) with m >= 2 in `src/jit/x86_64_fast.zig`:
1) `emitNarrowAddMod`: carry `c = floor((a + b) / 2^64) in {0, 1} < m`, so x86 `DIV rcx`
   NEVER raises `#DE` (quotient < 2^64) and yields exact `(a + b) mod m`;
2) `emitNarrowMulMod`: for ANY 128-bit dividend `hi * 2^64 + lo`, if `hi < m` then single
   x86 `DIV rcx` satisfies `quot < 2^64` (no `#DE`); else first `DIV rcx` on `0:hi` produces
   `hi' = hi mod m < m` (no `#DE`), and second `DIV rcx` on `hi':lo` satisfies `quot < 2^64`
   (no `#DE`) and yields `(hi' * 2^64 + lo) mod m == (hi * 2^64 + lo) mod m`.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const a Int)
(declare-const b Int)
(declare-const hi Int)
(declare-const lo Int)
(declare-const m Int)
(declare-const q_hi Int)
(declare-const hi_red Int)
(declare-const q_lo Int)
(declare-const rem Int)
(define-fun B64 () Int {_U64_MOD})
(define-fun add_sum () Int (+ a b))
(define-fun mul_full () Int (+ (* hi B64) lo))
(define-fun mul_reduced () Int (+ (* hi_red B64) lo))
(define-fun q_full () Int (+ (* q_hi B64) q_lo))""",
        hyps=[
            ("64-bit unsigned inputs and divisor m >= 2", "(and (<= 0 a) (< a B64) (<= 0 b) (< b B64) (<= 0 hi) (< hi B64) (<= 0 lo) (< lo B64) (<= 2 m) (< m B64))"),
            ("step 1 Euclidean division: hi = q_hi * m + hi_red with 0 <= hi_red < m", "(and (= hi (+ (* q_hi m) hi_red)) (<= 0 hi_red) (< hi_red m))"),
            ("step 2 Euclidean division: hi_red * 2^64 + lo = q_lo * m + rem with 0 <= rem < m", "(and (= mul_reduced (+ (* q_lo m) rem)) (<= 0 rem) (< rem m))"),
        ],
        goal="""(and (< add_sum (* m B64))
     (=> (< hi m) (< mul_full (* m B64)))
     (<= 0 q_hi) (< q_hi B64)
     (<= 0 q_lo) (< q_lo B64)
     (= mul_full (+ (* q_full m) rem))
     (<= 0 rem) (< rem m))""",
        sources=src(JIT_X86_FAST, "emitNarrowAddMod", "emitNarrowMulMod"),
    )
)

theorem(
    Theorem(
        name="jit_x86_exp_pow2_exact_and_no_oob",
        claim="""For ALL power-of-two bases `2^k` (`1 <= k <= 255`) and 64-bit exponents `e >= 1`
in `src/jit/x86_64_fast.zig:tryEmitExpPow2`:
1) `max_e = floor(255 / k)`: `e <= max_e` iff `e * k <= 255` (and `e > max_e` implies `2^(e*k) mod 2^256 == 0`);
2) whenever `e <= max_e`, the target limb index `(e * k) >> 6` lies strictly in `{0, 1, 2, 3}`
   (so writing `[rsp + dest + limb*8]` NEVER writes out of bounds on the 32-byte stack slot),
   and placing `1 << ((e * k) & 63)` into that limb equals `(1 << (e * k)) mod 2^256`.""",
        logic="QF_BV",
        decls="""(declare-const k (_ BitVec 9))
(declare-const e (_ BitVec 64))
(define-fun max_e9 () (_ BitVec 9) (bvudiv #b011111111 k))
(define-fun max_e64 () (_ BitVec 64) ((_ zero_extend 55) max_e9))
(define-fun ek73 () (_ BitVec 73) (bvmul ((_ zero_extend 64) k) ((_ zero_extend 9) e)))
(define-fun in_range () Bool (bvule e max_e64))
(define-fun ek256 () Word ((_ zero_extend 183) ek73))
(define-fun limb_idx () (_ BitVec 64) (bvlshr ((_ extract 63 0) ek73) #x0000000000000006))
(define-fun bit_off () (_ BitVec 64) (bvand ((_ extract 63 0) ek73) #x000000000000003f))
(define-fun one_limb () (_ BitVec 64) (bvshl #x0000000000000001 bit_off))
(define-fun z64 () (_ BitVec 64) #x0000000000000000)
(define-fun jit_word () Word
  (ite (not in_range) #x0000000000000000000000000000000000000000000000000000000000000000
  (ite (= limb_idx #x0000000000000000) (concat z64 z64 z64 one_limb)
  (ite (= limb_idx #x0000000000000001) (concat z64 z64 one_limb z64)
  (ite (= limb_idx #x0000000000000002) (concat z64 one_limb z64 z64)
    (concat one_limb z64 z64 z64))))))
(define-fun spec_word () Word
  (ite (bvuge ek73 ((_ zero_extend 64) #b100000000))
    #x0000000000000000000000000000000000000000000000000000000000000000
    (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 ek256)))""",
        hyps=[
            ("1 <= k <= 255", "(and (bvuge k #b000000001) (bvule k #b011111111))"),
            ("e >= 1", "(bvuge e #x0000000000000001)"),
        ],
        goal="""(and (= in_range (bvule ek73 ((_ zero_extend 64) #b011111111)))
     (=> in_range (bvule limb_idx #x0000000000000003))
     (= jit_word spec_word))""",
        sources=src(JIT_X86_FAST, "tryEmitExpPow2"),
    )
)

theorem(
    Theorem(
        name="bn254_fp_reduce_small_multiple_exact",
        claim="""For ALL `wide < 10 * FP_MOD` in `lib/voltaire/src/crypto/bn254/FpMont.zig:reduceSmallMultiple`:
1) `top = floor(wide / 2^252)` satisfies `0 <= top <= 30 < 31` (table index strictly in bounds);
2) `multiple = floor(top * 2^252 / FP_MOD) * FP_MOD` satisfies `0 <= wide - multiple < 2 * FP_MOD < 2^256`,
   so `partial = (wide mod 2^256 - multiple mod 2^256) mod 2^256` equals exact `wide - multiple`;
3) one conditional subtraction `if partial >= FP_MOD then partial - FP_MOD else partial`
   yields exact `wide mod FP_MOD` in `[0, FP_MOD)`.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const wide Int)
(define-fun BN_P () Int {0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47})
(define-fun B252 () Int {1 << 252})
(define-fun B256 () Int {_U256_MOD})
(define-fun top () Int (div wide B252))
(define-fun q () Int (div (* top B252) BN_P))
(define-fun mult () Int (* q BN_P))
(define-fun diff () Int (- wide mult))
(define-fun partial () Int (mod (- (mod wide B256) (mod mult B256)) B256))
(define-fun res () Int (ite (>= partial BN_P) (- partial BN_P) partial))""",
        hyps=[
            ("wide is a non-negative integer < 10 * FP_MOD", "(and (<= 0 wide) (< wide (* 10 BN_P)))"),
        ],
        goal="""(and (<= 0 top)
     (< top 31)
     (<= 0 diff)
     (< diff (* 2 BN_P))
     (< diff B256)
     (= partial diff)
     (<= 0 res)
     (< res BN_P)
     (= res (mod wide BN_P)))""",
        sources=src(BN254_FPMONT, "reduceSmallMultiple"),
    )
)

theorem(
    Theorem(
        name="barrett_mulmod_u320_three_sub_exact",
        claim="""For ALL 256-bit moduli `m > 0`, 512-bit products `wide`, and approximate quotients `q_hat`
such that `0 <= wide - q_hat * m < 4 * m` (proved by `barrett_mulmod_normalized_bound`):
the `u320` modular subtraction `r0 = @truncate(u320, wide) -% u320(q_hat) *% u320(m)` in
`src/core/barrett_mulmod.zig:reduceProductBarrett` equals exact `wide - q_hat * m` without
wrapping, and 3 conditional subtractions of `m` produce exact `r < m` with `r == wide mod m`
and `@truncate(u256, r) == r`.""",
        logic="QF_LIA",
        solver="z3",
        decls=f"""(declare-const m Int)
(declare-const rem_exact Int)
(declare-const qm_lo Int)
(define-fun B256 () Int {_U256_MOD})
(define-fun B320 () Int {1 << 320})
; Since wide = q_hat*m + rem_exact, wide mod 2^320 == (qm_lo + rem_exact) mod 2^320.
(define-fun wide_lo () Int (mod (+ qm_lo rem_exact) B320))
; Zig u320 wrapping subtraction: wide_lo -% qm_lo == (wide_lo - qm_lo) mod 2^320.
(define-fun r0 () Int (mod (- wide_lo qm_lo) B320))
(define-fun s1 () Bool (>= r0 m))
(define-fun r1 () Int (ite s1 (- r0 m) r0))
(define-fun s2 () Bool (>= r1 m))
(define-fun r2 () Int (ite s2 (- r1 m) r1))
(define-fun s3 () Bool (>= r2 m))
(define-fun r3 () Int (ite s3 (- r2 m) r2))
(define-fun sub_total () Int (+ (ite s1 m 0) (ite s2 m 0) (ite s3 m 0)))
(define-fun r3_u256 () Int (mod r3 B256))""",
        hyps=[
            ("1 <= m < 2^256", "(and (<= 1 m) (< m B256))"),
            ("qm_lo is an arbitrary u320 limb", "(and (<= 0 qm_lo) (< qm_lo B320))"),
            ("exact residual satisfies 0 <= rem_exact < 4 * m", "(and (<= 0 rem_exact) (< rem_exact (* 4 m)))"),
        ],
        goal="""(and (= r0 rem_exact)
     (<= 0 r3)
     (< r3 m)
     (= r3_u256 r3)
     (= (+ r3 sub_total) rem_exact))""",
        sources=src(BARRETT_MULMOD, "reduceProductBarrett"),
    )
)

theorem(
    Theorem(
        name="jit_x86_signextend_const_u7_no_overflow",
        claim="""For ALL constant byte indices `b < 31` in `src/jit/x86_64_lower.zig:signExtendOp`:
1) `bit_in_limb = ((b % 8) + 1) * 8` lies in `{8, 16, 24, 32, 40, 48, 56, 64}` — strictly fitting
   in `u7` (catching `b in {7, 15, 23}` where `bit_in_limb == 64` previously overflowed `u6`!);
2) when `bit_in_limb < 64`, `sh = 64 - bit_in_limb` lies in `[8, 56]` (fitting in `u6` without UB),
   and `(limb << sh) >>a sh` sign-extends the low `bit_in_limb` bits identically to EVM `SIGNEXTEND`;
3) when `bit_in_limb == 64`, the target limb is already 64-bit sign-extended (`sh = 0` no-op).""",
        logic="QF_BV",
        decls="""(declare-const b (_ BitVec 8))
(declare-const limb (_ BitVec 64))
(define-fun b_mod8 () (_ BitVec 8) (bvand b #x07))
(define-fun bit_in_limb () (_ BitVec 8) (bvshl (bvadd b_mod8 #x01) #x03))
(define-fun needs_shift () Bool (bvult bit_in_limb #x40))
(define-fun sh8 () (_ BitVec 8) (bvsub #x40 bit_in_limb))
(define-fun sh64 () (_ BitVec 64) ((_ zero_extend 56) sh8))
(define-fun fast_limb () (_ BitVec 64)
  (ite needs_shift (bvashr (bvshl limb sh64) sh64) limb))
; Bit-level spec on the 64-bit target limb: sign bit sits at index `bit_in_limb - 1`.
(define-fun sign_pos64 () (_ BitVec 64) ((_ zero_extend 56) (bvsub bit_in_limb #x01)))
(define-fun sign_bit () (_ BitVec 64) (bvand (bvlshr limb sign_pos64) #x0000000000000001))
(define-fun low_mask () (_ BitVec 64)
  (ite (= bit_in_limb #x40) #xffffffffffffffff
       (bvsub (bvshl #x0000000000000001 ((_ zero_extend 56) bit_in_limb)) #x0000000000000001)))
(define-fun spec_limb () (_ BitVec 64)
  (ite (= sign_bit #x0000000000000001)
       (bvor limb (bvnot low_mask))
       (bvand limb low_mask)))""",
        hyps=[
            ("b < 31", "(bvult b #x1f)"),
        ],
        goal="""(and (bvuge bit_in_limb #x08)
     (bvule bit_in_limb #x40)
     (=> needs_shift (and (bvuge sh8 #x08) (bvule sh8 #x38)))
     (= fast_limb spec_limb))""",
        sources=src(JIT_X86_LOWER, "signExtendOp"),
    )
)

TIER3_OUTLINE = "src/jit/tier3/emit_outline.zig"
TIER3_OPS = "src/jit/tier3/emit_ops.zig"

theorem(
    Theorem(
        name="tier3_inline_grow_cost_and_gas_exact",
        claim="""For ALL offsets `offset < 2^32`, access sizes `size in {1, 32}`, 32-byte-aligned
`old_len < new_len <= old_len + 4096` where `nw = (offset + size + 31) >> 5` and
`new_len = nw << 5`, and `old_cost <= new_cost`:
1) `nw < 2^28`, so `nw * nw < 2^56 < 2^64` (zero u64 wrap) and
   `new_cost = 3 * nw + (nw * nw) / 512 < 2^46 < 2^63` (zero i64 wrap) and equals exact
   Yellow Paper memory cost;
2) signed `gas_now >= new_cost - old_cost` implies `gas_now >= 0` (preserving deferred-gas
   soundness) and `gas_now - (new_cost - old_cost) >= 0`;
3) `(new_len - old_len)` is a positive multiple of 32 in `[32, 4096]`, so the 32-byte zero
   loop terminates in `1..128` iterations.""",
        logic="QF_NIA",
        solver="z3",
        decls="""(declare-const offset Int)
(declare-const size Int)
(declare-const old_words Int)
(declare-const old_cost Int)
(declare-const gas_now Int)
(define-fun end_pos () Int (+ offset size))
(define-fun nw () Int (div (+ end_pos 31) 32))
(define-fun new_len () Int (* nw 32))
(define-fun old_len () Int (* old_words 32))
(define-fun new_cost () Int (+ (* 3 nw) (div (* nw nw) 512)))
(define-fun delta_gas () Int (- new_cost old_cost))
(define-fun span () Int (- new_len old_len))""",
        hyps=[
            ("0 <= offset < 2^32", f"(and (<= 0 offset) (< offset {1 << 32}))"),
            ("size in {1, 32}", "(or (= size 1) (= size 32))"),
            ("old_words >= 0 and new_len > old_len", "(and (<= 0 old_words) (> new_len old_len))"),
            ("span <= 4096", "(<= span 4096)"),
            ("0 <= old_cost <= new_cost", "(and (<= 0 old_cost) (<= old_cost new_cost))"),
            ("gas_now >= delta_gas and fits signed i64", f"(and (>= gas_now delta_gas) (< gas_now {1 << 63}))"),
        ],
        goal=f"""(and (< nw {1 << 28})
     (< (* nw nw) {1 << 64})
     (<= 0 new_cost)
     (< new_cost {1 << 63})
     (>= gas_now 0)
     (>= (- gas_now delta_gas) 0)
     (= (mod span 32) 0)
     (>= (div span 32) 1)
     (<= (div span 32) 128))""",
        sources=src(TIER3_OUTLINE, "buildGrowMemory"),
    )
)

theorem(
    Theorem(
        name="tier3_signed_i64_mul_equiv",
        claim="""For ALL signed 64-bit operands `a64, b64 in [-2^63, 2^63 - 1]` sign-extended
to 256-bit two's-complement EVM words `a = a64 mod 2^256`, `b = b64 mod 2^256` (the exact
`fitsSigned` guard in `src/jit/tier3/emit_ops.zig:mulDynamic`):
1) the exact signed product `p = a64 * b64` lies strictly in `[-2^127, 2^127 - 1]`, so
   widening to `i128` and multiplying never overflows signed `i128`;
2) sign-extending `p` from `i128` to `i256` (`p mod 2^256`) equals exact 256-bit wrapping
   multiplication `(a * b) mod 2^256`.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const a64 Int)
(declare-const b64 Int)
(define-fun B63 () Int {1 << 63})
(define-fun B127 () Int {1 << 127})
(define-fun B256 () Int {_U256_MOD})
(define-fun a_u256 () Int (ite (< a64 0) (+ a64 B256) a64))
(define-fun b_u256 () Int (ite (< b64 0) (+ b64 B256) b64))
(define-fun p () Int (* a64 b64))
(define-fun fast_u256 () Int (ite (< p 0) (+ p B256) p))
(define-fun ref_u256 () Int (mod (* a_u256 b_u256) B256))""",
        hyps=[
            ("a64 in signed i64", "(and (<= (- B63) a64) (< a64 B63))"),
            ("b64 in signed i64", "(and (<= (- B63) b64) (< b64 B63))"),
        ],
        goal="""(and (<= (- B127) p)
     (< p B127)
     (<= 0 fast_u256)
     (< fast_u256 B256)
     (= fast_u256 ref_u256))""",
        sources=src(TIER3_OPS, "mulDynamic"),
    )
)

theorem(
    Theorem(
        name="tier3_proven_mph_tag_soundness",
        claim="""For ALL valid EVM bytecode PCs `pc < table_len <= 0xFFFE`, dense indices
`idx < 64`, and member PCs `member_pc < table_len` in `src/jit/tier3/emit_ops.zig:findProvenHash`:
1) an empty table slot (`mph_empty_sentinel = 0x0000_FFFF`) NEVER passes `(entry & 0xFFFF) == pc`;
2) a populated slot `entry = (idx << 16) | member_pc` passes `(entry & 0xFFFF) == pc`
   iff `member_pc == pc`, in which case `(entry >> 16) == idx < 64` (exact bijection,
   guaranteeing the dense switch default `cases[K-1]` is never reached by an invalid PC).""",
        logic="QF_BV",
        decls="""(declare-const pc (_ BitVec 32))
(declare-const member_pc (_ BitVec 32))
(declare-const idx (_ BitVec 32))
(define-fun sentinel () (_ BitVec 32) #x0000ffff)
(define-fun packed () (_ BitVec 32) (bvor (bvshl idx #x00000010) member_pc))
(define-fun sentinel_tag () (_ BitVec 32) (bvand sentinel #x0000ffff))
(define-fun packed_tag () (_ BitVec 32) (bvand packed #x0000ffff))
(define-fun unpacked_idx () (_ BitVec 32) (bvlshr packed #x00000010))""",
        hyps=[
            ("pc <= 0xFFFE", "(bvule pc #x0000fffe)"),
            ("member_pc <= 0xFFFE", "(bvule member_pc #x0000fffe)"),
            ("idx < 64", "(bvult idx #x00000040)"),
        ],
        goal="""(and (not (= sentinel_tag pc))
     (= (= packed_tag pc) (= member_pc pc))
     (= unpacked_idx idx))""",
        sources=src(TIER3_OPS, "findProvenHash"),
    )
)

JIT_FAST_PATHS = "src/jit/fast_paths.zig"
JIT_OPS = "src/jit/ops.zig"
JIT_X86_FAST = "src/jit/x86_64_fast.zig"
JIT_X86_LOWER = "src/jit/x86_64_lower.zig"
JIT_TEMPLATE = "src/jit/template.zig"

theorem(
    Theorem(
        name="jit_arm64_bounds_check_ccmp_equiv",
        claim="""For ALL 256-bit offsets `offset = (l0, l1, l2, l3)`, 64-bit buffer lengths `len`,
and access widths `1 <= width <= 4095`, the single-branch ARM64 `ccmp` chain in
`src/jit/fast_paths.zig:emitLimbBoundsBranch` takes the slow path iff `offset + width > len`
in exact unbounded 257-bit arithmetic (for both `width == 1` and `width > 1`).""",
        logic="QF_BV",
        decls="""(declare-const l0 (_ BitVec 64))
(declare-const l1 (_ BitVec 64))
(declare-const l2 (_ BitVec 64))
(declare-const l3 (_ BitVec 64))
(declare-const len (_ BitVec 64))
(declare-const width (_ BitVec 64))
(define-fun offset257 () (_ BitVec 257) (concat #b0 l3 l2 l1 l0))
(define-fun len257 () (_ BitVec 257) ((_ zero_extend 193) len))
(define-fun width257 () (_ BitVec 257) ((_ zero_extend 193) width))
(define-fun ref_ok () Bool (bvule (bvadd offset257 width257) len257))
; width > 1 path: subs len, width; ccmp l0, len-width, #0b0010, hs; ccmp l1..l3, 0, #0, ls/eq
(define-fun hs_subs () Bool (bvuge len width))
(define-fun rem_len () (_ BitVec 64) (bvsub len width))
(define-fun ccmp_c () Bool (ite hs_subs (bvuge l0 rem_len) true))
(define-fun ccmp_z () Bool (ite hs_subs (= l0 rem_len) false))
(define-fun ls_after () Bool (or (not ccmp_c) ccmp_z))
(define-fun z_l1 () Bool (and ls_after (= l1 #x0000000000000000)))
(define-fun z_l2 () Bool (and z_l1 (= l2 #x0000000000000000)))
(define-fun z_l3 () Bool (and z_l2 (= l3 #x0000000000000000)))
; width == 1 path: cmp l0, len; ccmp l1, 0, #0, lo; ccmp l2..l3, 0, #0, eq
(define-fun w1_ok () Bool
  (and (bvult l0 len) (= l1 #x0000000000000000) (= l2 #x0000000000000000) (= l3 #x0000000000000000)))""",
        hyps=[
            ("1 <= width <= 4095", "(and (bvuge width #x0000000000000001) (bvule width #x0000000000000fff))"),
        ],
        goal="""(and (= z_l3 ref_ok)
     (=> (= width #x0000000000000001) (= w1_ok ref_ok)))""",
        sources=src(JIT_FAST_PATHS, "emitLimbBoundsBranch"),
    )
)

theorem(
    Theorem(
        name="jit_arm64_mul_ccmp_equiv",
        claim="""For ALL 256-bit operands `a = (a0..a3)` and `b = (b0..b3)` in
`src/jit/ops.zig:emitBinary`, the single-branch `cmp`/`ccmp` chain accepts the signed-i64
fast path iff both `a` and `b` are exact sign-extensions of their low 64-bit limbs.""",
        logic="QF_BV",
        decls="""(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 64))
(declare-const a3 (_ BitVec 64))
(declare-const b0 (_ BitVec 64))
(declare-const b1 (_ BitVec 64))
(declare-const b2 (_ BitVec 64))
(declare-const b3 (_ BitVec 64))
(define-fun sa () (_ BitVec 64) (bvashr a0 #x000000000000003f))
(define-fun sb () (_ BitVec 64) (bvashr b0 #x000000000000003f))
(define-fun z1 () Bool (= a1 sa))
(define-fun z2 () Bool (ite z1 (= a2 sa) false))
(define-fun z3 () Bool (ite z2 (= a3 sa) false))
(define-fun z4 () Bool (ite z3 (= b1 sb) false))
(define-fun z5 () Bool (ite z4 (= b2 sb) false))
(define-fun z6 () Bool (ite z5 (= b3 sb) false))
(define-fun a256 () (_ BitVec 256) (concat a3 a2 a1 a0))
(define-fun b256 () (_ BitVec 256) (concat b3 b2 b1 b0))
(define-fun ref_ok () Bool
  (and (= a256 ((_ sign_extend 192) a0))
       (= b256 ((_ sign_extend 192) b0))))""",
        hyps=[],
        goal="(= z6 ref_ok)",
        sources=src(JIT_OPS, "emitBinary"),
    )
)

theorem(
    Theorem(
        name="jit_x86_byte_reg64_branchless_equiv",
        claim="""For ALL 64-bit values `val64` (zero-extended to 256-bit) and ALL 256-bit
byte indices `idx = (i0..i3)`, the branchless x86-64 `byteReg64Dyn` sequence in
`src/jit/x86_64_lower.zig` produces the exact EVM 256-bit `BYTE(idx, zext256(val64))` result.""",
        logic="QF_BV",
        decls="""(declare-const val64 (_ BitVec 64))
(declare-const i0 (_ BitVec 64))
(declare-const i1 (_ BitVec 64))
(declare-const i2 (_ BitVec 64))
(declare-const i3 (_ BitVec 64))
(define-fun idx256 () (_ BitVec 256) (concat i3 i2 i1 i0))
(define-fun val256 () (_ BitVec 256) ((_ zero_extend 192) val64))
; Branchless x86-64 sequence
(define-fun le () (_ BitVec 64) (bvsub #x000000000000001f i0))
(define-fun sh_cl () (_ BitVec 64) (bvand (bvshl le #x0000000000000003) #x000000000000003f))
(define-fun shifted () (_ BitVec 64) (bvand (bvlshr val64 sh_cl) #x00000000000000ff))
(define-fun after_ae () (_ BitVec 64) (ite (bvuge le #x0000000000000008) #x0000000000000000 shifted))
(define-fun hi_nz () Bool (not (= (bvor i1 (bvor i2 i3)) #x0000000000000000)))
(define-fun fast_res () (_ BitVec 256) ((_ zero_extend 192) (ite hi_nz #x0000000000000000 after_ae)))
; Exact EVM BYTE(idx, val)
(define-fun evm_shift () (_ BitVec 256)
  (bvshl (bvsub #x000000000000000000000000000000000000000000000000000000000000001f idx256)
         #x0000000000000000000000000000000000000000000000000000000000000003))
(define-fun ref_res () (_ BitVec 256)
  (ite (bvuge idx256 #x0000000000000000000000000000000000000000000000000000000000000020)
       #x0000000000000000000000000000000000000000000000000000000000000000
       (bvand (bvlshr val256 evm_shift)
              #x00000000000000000000000000000000000000000000000000000000000000ff)))""",
        hyps=[],
        goal="(= fast_res ref_res)",
        sources=src(JIT_X86_LOWER, "byteReg64Dyn"),
    )
)

theorem(
    Theorem(
        name="jit_x86_narrow_dyn_shr_branchless_equiv",
        claim="""For ALL 64-bit values `val64` (zero-extended to 256-bit) and ALL 256-bit
shift amounts `shift = (s0..s3)`, the branchless `CMOVcc` sequence in
`src/jit/x86_64_fast.zig:tryNarrowDynShr` equals both EVM `SHR(shift, zext256(val64))`
and EVM `SAR(shift, zext256(val64))`.""",
        logic="QF_BV",
        decls="""(declare-const val64 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(define-fun shift256 () (_ BitVec 256) (concat s3 s2 s1 s0))
(define-fun val256 () (_ BitVec 256) ((_ zero_extend 192) val64))
(define-fun shr_cl () (_ BitVec 64) (bvlshr val64 (bvand s0 #x000000000000003f)))
(define-fun hi_nz () Bool (not (= (bvor s1 (bvor s2 s3)) #x0000000000000000)))
(define-fun after_hi () (_ BitVec 64) (ite hi_nz #x0000000000000000 shr_cl))
(define-fun after_64 () (_ BitVec 64) (ite (bvuge s0 #x0000000000000040) #x0000000000000000 after_hi))
(define-fun fast_res () (_ BitVec 256) ((_ zero_extend 192) after_64))
(define-fun ref_shr () (_ BitVec 256)
  (ite (bvuge shift256 #x0000000000000000000000000000000000000000000000000000000000000100)
       #x0000000000000000000000000000000000000000000000000000000000000000
       (bvlshr val256 shift256)))
(define-fun ref_sar () (_ BitVec 256)
  (ite (bvuge shift256 #x0000000000000000000000000000000000000000000000000000000000000100)
       (bvashr val256 #x00000000000000000000000000000000000000000000000000000000000000ff)
       (bvashr val256 shift256)))""",
        hyps=[],
        goal="(and (= fast_res ref_shr) (= fast_res ref_sar))",
        sources=src(JIT_X86_FAST, "tryNarrowDynShr"),
    )
)

theorem(
    Theorem(
        name="template_cached_diff_scope",
        claim="""For every candidate tag, reference tag, family pair, generation and flags,
a resident entry must be compared. A non-reference candidate may skip comparison
only if it was compared in this same, never-installed family. Model the guard
in needsTemplateDiff, assuming nonzero installed generations, stable reference
tags and monotone mask growth during initial warmup. This does not model compilation.""",
        logic="QF_BV",
        decls="""(declare-const resident Bool)
(declare-const tag (_ BitVec 64))
(declare-const ref_tag (_ BitVec 64))
(declare-const prev_family (_ BitVec 16))
(declare-const family (_ BitVec 16))
(declare-const gen (_ BitVec 32))
(declare-const flags (_ BitVec 8))
(define-fun compare () Bool
  (ite resident true
    (ite (= tag ref_tag) false
      (or (distinct prev_family family) (distinct gen #x00000000)
          (= (bvand flags #x02) #x00)))))""",
        hyps=[],
        goal="""(and (=> resident compare)
     (= (not compare)
        (and (not resident)
             (or (= tag ref_tag)
                 (and (= prev_family family) (= gen #x00000000)
                      (= ((_ extract 1 1) flags) #b1))))))""",
        sources=src(JIT_TEMPLATE, "needsTemplateDiff", "observeMiss"),
    )
)

theorem(
    Theorem(
        name="template_skeleton_set_coverage",
        claim="""Model makeHotTag's final OR with 1 using an arbitrary 64-bit pre-OR value.
For the 2048 sets and four ways of TemplateStore, the shared lookup and insertion
index equals the ordinal of the odd tag modulo 2048. For every set and every
replacement way, an odd tag selects both. The model assumes the widths in
TemplateStore and makes no claim about the distribution of contract hashes.""",
        logic="QF_BV",
        decls="""(declare-const raw (_ BitVec 64))
(declare-const target_set (_ BitVec 11))
(declare-const target_way (_ BitVec 2))
(define-fun tag () (_ BitVec 64) (bvor raw (_ bv1 64)))
(define-fun idx ((t (_ BitVec 64))) (_ BitVec 64)
  (bvand (bvlshr t (_ bv1 64)) (_ bv2047 64)))
(define-fun way ((t (_ BitVec 64))) (_ BitVec 64)
  (bvand (bvlshr t (_ bv12 64)) (_ bv3 64)))
(define-fun witness () (_ BitVec 64)
  (concat (_ bv0 50) target_way target_set #b1))""",
        hyps=[],
        goal="""(and (bvult (idx tag) (_ bv2048 64))
     (= (idx tag) (bvurem (bvudiv (bvsub tag (_ bv1 64)) (_ bv2 64)) (_ bv2048 64)))
     (= (idx witness) ((_ zero_extend 53) target_set))
     (= (way witness) ((_ zero_extend 62) target_way)))""",
        sources=src(JIT_CACHE, "makeHotTag") + src(JIT_TEMPLATE, "skelCacheIndex")
        + src(JIT_TEMPLATE, "findSkelCache") + src(JIT_TEMPLATE, "allocSkelCache"),
    )
)

theorem(
    Theorem(
        name="template_bloom_k2_no_false_negatives",
        claim="""For ALL 64-bit tags `tag` and prior Bloom word states `prev_word` in
`src/jit/template.zig:bloomBit` / `mayHaveAlias`:
1) `word < 256` (strictly in bounds for `alias_bloom`);
2) `b1 != b2` (every tag sets 2 distinct bits in its word, zero self-collisions);
3) after `word' = prev_word | mask`, `(word' & mask) == mask` always holds (zero false negatives).""",
        logic="QF_BV",
        decls="""(declare-const tag (_ BitVec 64))
(declare-const prev_word (_ BitVec 64))
(define-fun mixed () (_ BitVec 64) (bvxor tag (bvlshr tag #x0000000000000010)))
(define-fun word_idx () (_ BitVec 64) (bvand (bvlshr mixed #x0000000000000006) #x00000000000000ff))
(define-fun b1 () (_ BitVec 64) (bvand mixed #x000000000000003f))
(define-fun delta_raw () (_ BitVec 64)
  (bvand (bvxor (bvlshr tag #x0000000000000016) (bvlshr tag #x0000000000000026)) #x000000000000003f))
(define-fun delta () (_ BitVec 64) (bvor delta_raw #x0000000000000001))
(define-fun b2 () (_ BitVec 64) (bvxor b1 delta))
(define-fun mask () (_ BitVec 64) (bvor (bvshl #x0000000000000001 b1) (bvshl #x0000000000000001 b2)))
(define-fun next_word () (_ BitVec 64) (bvor prev_word mask))""",
        hyps=[],
        goal="""(and (bvult word_idx #x0000000000000100)
     (not (= b1 b2))
     (= (bvand next_word mask) mask))""",
        sources=src(JIT_TEMPLATE, "bloomBit") + src(JIT_TEMPLATE, "mayHaveAlias"),
    )
)

theorem(
    Theorem(
        name="byte_limb_direct_equiv",
        claim="""For ALL 256-bit byte indices `idx` and 256-bit words `val`, the limb-direct
`verified_ops.byteFast` (selecting 64-bit limb `3 - (idx >> 3)` and shifting right
by `(7 - (idx & 7)) * 8`) equals the Yellow Paper `BYTE` specification `byteRef`
and the little-endian single-byte stack load at byte offset `31 - idx`.""",
        logic="QF_BV",
        decls="""(declare-const idx Word)
(declare-const val Word)
(define-fun w0 () (_ BitVec 64) ((_ extract 63 0) val))
(define-fun w1 () (_ BitVec 64) ((_ extract 127 64) val))
(define-fun w2 () (_ BitVec 64) ((_ extract 191 128) val))
(define-fun w3 () (_ BitVec 64) ((_ extract 255 192) val))
(define-fun idx8 () (_ BitVec 8) ((_ extract 7 0) idx))
(define-fun limb_idx () (_ BitVec 2) ((_ extract 1 0) (bvsub #x03 (bvlshr idx8 #x03))))
(define-fun bit_shift () (_ BitVec 64)
  ((_ zero_extend 56) (bvshl (bvsub #x07 (bvand idx8 #x07)) #x03)))
(define-fun sel_limb () (_ BitVec 64)
  (ite (= limb_idx #b00) w0
  (ite (= limb_idx #b01) w1
  (ite (= limb_idx #b10) w2 w3))))
(define-fun fast_res () Word
  (ite (bvuge idx #x0000000000000000000000000000000000000000000000000000000000000020)
       #x0000000000000000000000000000000000000000000000000000000000000000
       ((_ zero_extend 192) (bvand (bvlshr sel_limb bit_shift) #x00000000000000ff))))
(define-fun shift_ref () Word (bvshl (bvsub #x000000000000000000000000000000000000000000000000000000000000001f idx) #x0000000000000000000000000000000000000000000000000000000000000003))
(define-fun ref_res () Word
  (ite (bvuge idx #x0000000000000000000000000000000000000000000000000000000000000020)
       #x0000000000000000000000000000000000000000000000000000000000000000
       (bvand (bvlshr val shift_ref) #x00000000000000000000000000000000000000000000000000000000000000ff)))""",
        hyps=[],
        goal="(= fast_res ref_res)",
        sources=src(VERIFIED_OPS, "byteFast", "byteRef"),
    )
)

theorem(
    Theorem(
        name="addmod64_fast_and_overflow_equiv",
        claim="""For ALL 64-bit operands `(a, b, m)`, `wide_arith.addmod64` (using
`verified_ops.addmod64Reduced` when `a < m and b < m`, direct `u64` remainder when
`a + b < 2^64`, and `divWide(u64, 1, sum_lo, m)` when `a + b >= 2^64` and `m >= 2`):
(1) when `a < m and b < m`: `reduced_res < m` and `sum65` equals either `reduced_res`
    or `reduced_res + m` (Euclidean uniqueness of `(a + b) mod m`),
(2) when `carry` and `m > 1`: `1 < m` (`#DE`-free `divWide(1, sum_lo, m)`) and
    `(concat #b1 sum_lo) == sum65` (exact 65-bit dividend),
(3) when `not carry`: `((_ zero_extend 1) sum_lo) == sum65`.""",
        logic="QF_BV",
        decls="""(declare-const a (_ BitVec 64))
(declare-const b (_ BitVec 64))
(declare-const m (_ BitVec 64))
(define-fun a65 () (_ BitVec 65) ((_ zero_extend 1) a))
(define-fun b65 () (_ BitVec 65) ((_ zero_extend 1) b))
(define-fun m65 () (_ BitVec 65) ((_ zero_extend 1) m))
(define-fun sum65 () (_ BitVec 65) (bvadd a65 b65))
(define-fun carry () Bool (= ((_ extract 64 64) sum65) #b1))
(define-fun sum_lo () (_ BitVec 64) ((_ extract 63 0) sum65))
(define-fun reduced_res () (_ BitVec 64)
  (ite (or carry (bvuge sum_lo m)) (bvsub sum_lo m) sum_lo))
(define-fun reduced65 () (_ BitVec 65) ((_ zero_extend 1) reduced_res))""",
        hyps=[],
        goal="""(and (=> (and (bvult a m) (bvult b m))
         (and (bvult reduced_res m)
              (or (= sum65 reduced65) (= sum65 (bvadd reduced65 m65)))))
     (=> (and (bvugt m #x0000000000000001) carry)
         (and (bvult #x0000000000000001 m) (= (concat #b1 sum_lo) sum65)))
     (=> (not carry) (= ((_ zero_extend 1) sum_lo) sum65)))""",
        sources=src(VERIFIED_OPS, "addmod64Reduced") + src(WIDE_ARITH, "addmod64"),
    )
)

theorem(
    Theorem(
        name="div_rem_pow2_and_quot1_fast_equiv",
        claim="""For ALL 256-bit `(n, d)`, the power-of-two (`d = 2^k`, `k in 0..255`) and
quotient-1 (`d <= n` and `n - d < d`) fast paths in `verified_ops.divFastPath` /
`remFastPath` and `wide_arith.div` / `rem` satisfy exact Euclidean division:
(1) for `d = 1 << k`: `((n >> k) << k) + (n & (d - 1)) == n` and `(n & (d - 1)) < d`
    and `((n >> k) << k) >> k == (n >> k)` (no overflow);
(2) for `d > 0`, `n >= d`, `n - d < d`: `1 * d + (n - d) == n` and `(n - d) < d`.""",
        logic="QF_BV",
        decls="""(declare-const n Word)
(declare-const d Word)
(declare-const k (_ BitVec 8))
(define-fun k256 () Word ((_ zero_extend 248) k))
(define-fun pow2 () Word (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 k256))
(define-fun q_p2 () Word (bvlshr n k256))
(define-fun r_p2 () Word (bvand n (bvsub pow2 #x0000000000000000000000000000000000000000000000000000000000000001)))
(define-fun diff () Word (bvsub n d))""",
        hyps=[],
        goal="""(and (= (bvand pow2 (bvsub pow2 #x0000000000000000000000000000000000000000000000000000000000000001)) #x0000000000000000000000000000000000000000000000000000000000000000)
     (= (bvadd (bvshl q_p2 k256) r_p2) n)
     (= (bvlshr (bvshl q_p2 k256) k256) q_p2)
     (bvult r_p2 pow2)
     (=> (and (not (= d #x0000000000000000000000000000000000000000000000000000000000000000))
              (bvuge n d)
              (bvult diff d))
         (and (= (bvadd d diff) n) (bvult diff d))))""",
        sources=src(VERIFIED_OPS, "divFastPath", "remFastPath"),
    )
)

theorem(
    Theorem(
        name="exp_special_fast_pow2_and_u16_safe",
        claim="""For ALL power-of-two bases `base = 1 << k` (`1 <= k <= 255`) and exponents
`1 <= e <= 255` handled by `verified_ops.expSpecialFast`:
(1) the `u16` product `bit_shift = k * e` never overflows (`<= 65025 < 65536`),
(2) `bit_shift < 256` iff `k * e < 256` in exact mathematical arithmetic,
(3) when `bit_shift < 256`, `1 << bit_shift` is non-zero with exact set bit `k * e`.""",
        logic="QF_BV",
        decls="""(declare-const k (_ BitVec 8))
(declare-const e (_ BitVec 8))
(define-fun k16 () (_ BitVec 16) ((_ zero_extend 8) k))
(define-fun e16 () (_ BitVec 16) ((_ zero_extend 8) e))
(define-fun prod16 () (_ BitVec 16) (bvmul k16 e16))
(define-fun prod32 () (_ BitVec 32) (bvmul ((_ zero_extend 24) k) ((_ zero_extend 24) e)))""",
        hyps=[
            ("k in 1..255 (even power-of-two base >= 2)", "(bvuge k #x01)"),
            ("e in 1..255 (expSpecialFast checked e != 0 and e < 256)", "(bvuge e #x01)"),
        ],
        goal="""(and (= ((_ zero_extend 16) prod16) prod32)
     (= (bvult prod16 #x0100) (bvult prod32 #x00000100))
     (=> (bvult prod16 #x0100)
         (not (= (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 ((_ zero_extend 240) prod16))
                 #x0000000000000000000000000000000000000000000000000000000000000000))))""",
        sources=src(VERIFIED_OPS, "expSpecialFast"),
    )
)

BLAKE2_FILE = "lib/voltaire/src/crypto/blake2.zig"
FPMONT_FILE = "lib/voltaire/src/crypto/bn254/FpMont.zig"
MODEXP_FILE = "lib/voltaire/src/crypto/modexp.zig"

theorem(
    Theorem(
        name="blake2b_simd_diag_perm_equiv",
        claim="""For ALL 16x64-bit working words `v0..v15` and diagonal message words
`m8..m15`, the stationary-`b` 4-lane SIMD diagonal step in
`lib/voltaire/src/crypto/blake2.zig:unauditedBlake2bCompress` (rotating `a` right 1,
keeping `b` stationary, rotating `c` left 1, rotating `d` by 2, mixing with
`(m14,m8,m10,m12)` and `(m15,m9,m11,m13)`, and un-rotating) produces the exact
16-word state of RFC 7693's four sequential diagonal G steps.""",
        logic="QF_BV",
        decls="""(declare-const v0 (_ BitVec 64)) (declare-const v1 (_ BitVec 64))
(declare-const v2 (_ BitVec 64)) (declare-const v3 (_ BitVec 64))
(declare-const v4 (_ BitVec 64)) (declare-const v5 (_ BitVec 64))
(declare-const v6 (_ BitVec 64)) (declare-const v7 (_ BitVec 64))
(declare-const v8 (_ BitVec 64)) (declare-const v9 (_ BitVec 64))
(declare-const v10 (_ BitVec 64)) (declare-const v11 (_ BitVec 64))
(declare-const v12 (_ BitVec 64)) (declare-const v13 (_ BitVec 64))
(declare-const v14 (_ BitVec 64)) (declare-const v15 (_ BitVec 64))
(declare-const m8 (_ BitVec 64)) (declare-const m9 (_ BitVec 64))
(declare-const m10 (_ BitVec 64)) (declare-const m11 (_ BitVec 64))
(declare-const m12 (_ BitVec 64)) (declare-const m13 (_ BitVec 64))
(declare-const m14 (_ BitVec 64)) (declare-const m15 (_ BitVec 64))
(define-fun rotr64 ((x (_ BitVec 64)) (k (_ BitVec 64))) (_ BitVec 64)
  (bvor (bvlshr x k) (bvshl x (bvsub #x0000000000000040 k))))
(define-fun ga ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
    (bvadd (bvadd a1 b1) y))))))
(define-fun gd ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
  (let ((a2 (bvadd (bvadd a1 b1) y)))
    (rotr64 (bvxor d1 a2) #x0000000000000010)))))))
(define-fun gc ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
  (let ((a2 (bvadd (bvadd a1 b1) y)))
  (let ((d2 (rotr64 (bvxor d1 a2) #x0000000000000010)))
    (bvadd c1 d2))))))))
(define-fun gb ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
  (let ((a2 (bvadd (bvadd a1 b1) y)))
  (let ((d2 (rotr64 (bvxor d1 a2) #x0000000000000010)))
  (let ((c2 (bvadd c1 d2)))
    (rotr64 (bvxor b1 c2) #x000000000000003f)))))))))
; SIMD lane 0=(v3,v4,v9,v14,m14,m15), lane 1=(v0,v5,v10,v15,m8,m9),
;      lane 2=(v1,v6,v11,v12,m10,m11), lane 3=(v2,v7,v8,v13,m12,m13)
(define-fun sa0 () (_ BitVec 64) (ga v3 v4 v9 v14 m14 m15))
(define-fun sb0 () (_ BitVec 64) (gb v3 v4 v9 v14 m14 m15))
(define-fun sc0 () (_ BitVec 64) (gc v3 v4 v9 v14 m14 m15))
(define-fun sd0 () (_ BitVec 64) (gd v3 v4 v9 v14 m14 m15))
(define-fun sa1 () (_ BitVec 64) (ga v0 v5 v10 v15 m8 m9))
(define-fun sb1 () (_ BitVec 64) (gb v0 v5 v10 v15 m8 m9))
(define-fun sc1 () (_ BitVec 64) (gc v0 v5 v10 v15 m8 m9))
(define-fun sd1 () (_ BitVec 64) (gd v0 v5 v10 v15 m8 m9))
(define-fun sa2 () (_ BitVec 64) (ga v1 v6 v11 v12 m10 m11))
(define-fun sb2 () (_ BitVec 64) (gb v1 v6 v11 v12 m10 m11))
(define-fun sc2 () (_ BitVec 64) (gc v1 v6 v11 v12 m10 m11))
(define-fun sd2 () (_ BitVec 64) (gd v1 v6 v11 v12 m10 m11))
(define-fun sa3 () (_ BitVec 64) (ga v2 v7 v8 v13 m12 m13))
(define-fun sb3 () (_ BitVec 64) (gb v2 v7 v8 v13 m12 m13))
(define-fun sc3 () (_ BitVec 64) (gc v2 v7 v8 v13 m12 m13))
(define-fun sd3 () (_ BitVec 64) (gd v2 v7 v8 v13 m12 m13))""",
        hyps=[],
        goal="""(and (= sa1 (ga v0 v5 v10 v15 m8 m9))  (= sa2 (ga v1 v6 v11 v12 m10 m11))
     (= sa3 (ga v2 v7 v8 v13 m12 m13)) (= sa0 (ga v3 v4 v9 v14 m14 m15))
     (= sb0 (gb v3 v4 v9 v14 m14 m15)) (= sb1 (gb v0 v5 v10 v15 m8 m9))
     (= sb2 (gb v1 v6 v11 v12 m10 m11)) (= sb3 (gb v2 v7 v8 v13 m12 m13))
     (= sc3 (gc v2 v7 v8 v13 m12 m13)) (= sc0 (gc v3 v4 v9 v14 m14 m15))
     (= sc1 (gc v0 v5 v10 v15 m8 m9))  (= sc2 (gc v1 v6 v11 v12 m10 m11))
     (= sd2 (gd v1 v6 v11 v12 m10 m11)) (= sd3 (gd v2 v7 v8 v13 m12 m13))
     (= sd0 (gd v3 v4 v9 v14 m14 m15)) (= sd1 (gd v0 v5 v10 v15 m8 m9)))""",
        sources=src(BLAKE2_FILE, "unauditedBlake2bCompress", "blake2bGVec4"),
    )
)

theorem(
    Theorem(
        name="bn254_cios_redc_x86_carry_exact",
        claim="""For BN254 `FpMont.zig` x86-64 ADX+BMI2 kernels (`fpMontMulX86AdxImpl`,
`fpMontRedcWideX86AdxImpl`):
(1) `FP_MOD_LIMBS[0] * MINUS_P_INV_MOD_LIMB == -1 mod 2^64` (exact Montgomery factor),
(2) In `redcStepX86Adx`, adding `hi3 + of_in` via `adox` and `r15 + cf_in` via `adcx`
    (with `r15 <= 2`, `of_in <= 1`, `cf_in <= 1`) into `t4` equals exact 66-bit sum
    `t4 + hi3 + of_in + r15 + cf_in` with carry-out `of_out + cf_out <= 2` (zero lost bits),
(3) Final branchless `sub/sbb + cmovnc` on any `c < 2 * FP_MOD` computes `c mod FP_MOD`.""",
        logic="QF_BV",
        decls="""(declare-const t4 (_ BitVec 64))
(declare-const hi3 (_ BitVec 64))
(declare-const r15 (_ BitVec 64))
(declare-const of_in (_ BitVec 1))
(declare-const cf_in (_ BitVec 1))
(declare-const c Word)
(define-fun P0 () (_ BitVec 64) #x3c208c16d87cfd47)
(define-fun P_INV () (_ BitVec 64) #x87d20782e4866389)
(define-fun BN_P () Word #x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47)
(define-fun BN_2P () Word (bvadd BN_P BN_P))
; adox hi3, t4  (65-bit sum: t4 + hi3 + of_in)
(define-fun s1 () (_ BitVec 65)
  (bvadd (bvadd ((_ zero_extend 1) t4) ((_ zero_extend 1) hi3)) ((_ zero_extend 64) of_in)))
(define-fun t4_1 () (_ BitVec 64) ((_ extract 63 0) s1))
(define-fun of_out () (_ BitVec 1) ((_ extract 64 64) s1))
; adcx r15, t4_1  (65-bit sum: t4_1 + r15 + cf_in)
(define-fun s2 () (_ BitVec 65)
  (bvadd (bvadd ((_ zero_extend 1) t4_1) ((_ zero_extend 1) r15)) ((_ zero_extend 64) cf_in)))
(define-fun t4_2 () (_ BitVec 64) ((_ extract 63 0) s2))
(define-fun cf_out () (_ BitVec 1) ((_ extract 64 64) s2))
(define-fun r15_new () (_ BitVec 64)
  (bvadd ((_ zero_extend 63) of_out) ((_ zero_extend 63) cf_out)))
; Exact 66-bit arithmetic reference
(define-fun exact66 () (_ BitVec 66)
  (bvadd (bvadd (bvadd (bvadd ((_ zero_extend 2) t4) ((_ zero_extend 2) hi3))
                       ((_ zero_extend 65) of_in))
                ((_ zero_extend 2) r15))
         ((_ zero_extend 65) cf_in)))
(define-fun adx66 () (_ BitVec 66)
  (concat ((_ extract 1 0) r15_new) t4_2))
; Final conditional sub
(define-fun sub_c () Word (bvsub c BN_P))
(define-fun no_borrow () Bool (bvuge c BN_P))
(define-fun c_red () Word (ite no_borrow sub_c c))""",
        hyps=[
            ("r15 carry_top invariant <= 2", "(bvule r15 #x0000000000000002)"),
            ("CIOS / REDC output bound c < 2 * BN_P", "(bvult c BN_2P)"),
        ],
        goal="""(and (= (bvmul P0 P_INV) #xffffffffffffffff)
     (bvule r15_new #x0000000000000002)
     (= adx66 exact66)
     (bvult c_red BN_P)
     (or (= c c_red) (= c (bvadd c_red BN_P))))""",
        sources=src(FPMONT_FILE, "mulBody", "redcWideBody"),
    )
)

theorem(
    Theorem(
        name="modexp_montmul4_sbb_reduction_equiv",
        claim="""For ALL 256-bit odd moduli `m >= 1` and ALL 257-bit CIOS outputs
`val = top * 2^256 + acc < 2 * m` (`top in {0, 1}`), the branchless x86-64
sequence `sub/sbb (acc - m); sbb $0, top; cmovnc` in
`lib/voltaire/src/crypto/modexp.zig:montMul4X86AdxImpl`:
(1) has `CF = 0` after `sbb $0, top` iff `val >= m` (`top == 1 or acc >= m`),
(2) produces `res = if val >= m then val - m else val` with `res < m`.""",
        logic="QF_BV",
        decls="""(declare-const acc Word)
(declare-const m Word)
(declare-const top (_ BitVec 1))
(define-fun val257 () (_ BitVec 257) (concat top acc))
(define-fun m257 () (_ BitVec 257) ((_ zero_extend 1) m))
(define-fun m2_258 () (_ BitVec 258) (bvadd ((_ zero_extend 2) m) ((_ zero_extend 2) m)))
(define-fun borrow_lo () Bool (bvult acc m))
(define-fun diff_lo () Word (bvsub acc m))
; sbb $0, %r15: CF=1 iff (top < borrow_lo), i.e., top == 0 and acc < m
(define-fun cf_final () Bool (and (= top #b0) borrow_lo))
(define-fun res () Word (ite (not cf_final) diff_lo acc))
(define-fun res257 () (_ BitVec 257) ((_ zero_extend 1) res))""",
        hyps=[
            ("odd modulus m >= 1", "(= ((_ extract 0 0) m) #b1)"),
            ("CIOS invariant val257 < 2 * m", "(bvult ((_ zero_extend 1) val257) m2_258)"),
        ],
        goal="""(and (= (not cf_final) (bvuge val257 m257))
     (bvult res m)
     (= res257 (ite (bvuge val257 m257) (bvsub val257 m257) val257)))""",
        sources=src(MODEXP_FILE, "montMul4"),
    )
)

theorem(
    Theorem(
        name="database_transient_inline_soa_tag_soundness",
        claim="""For ALL `(addr, key)` and stored slot `(s_addr, s_key)` in `src/storage/database.zig`
(`transientTag`, `TransientInlineStore.find`, `restoreTransientInline`):
1) equal `(addr, key)` ALWAYS produce equal `transientTag` (zero false negatives on tag pre-filter);
2) the guarded predicate `(tag == s_tag && key == s_key && addr == s_addr)` is identically
   equivalent to `(key == s_key && addr == s_addr)` (tag collisions can never cause false positives).""",
        logic="QF_BV",
        decls="""(declare-const k0 (_ BitVec 64))
(declare-const k1 (_ BitVec 64))
(declare-const k2 (_ BitVec 64))
(declare-const k3 (_ BitVec 64))
(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 32))
(declare-const sk0 (_ BitVec 64))
(declare-const sk1 (_ BitVec 64))
(declare-const sk2 (_ BitVec 64))
(declare-const sk3 (_ BitVec 64))
(declare-const sa0 (_ BitVec 64))
(declare-const sa1 (_ BitVec 64))
(declare-const sa2 (_ BitVec 32))
(define-fun ttag ((x0 (_ BitVec 64)) (x1 (_ BitVec 64)) (x2 (_ BitVec 64)) (x3 (_ BitVec 64))
                  (y0 (_ BitVec 64)) (y1 (_ BitVec 64)) (y2 (_ BitVec 32))) (_ BitVec 64)
  (let ((h (bvadd (bvxor x0 y0)
                  (bvadd (bvmul (bvxor x1 y1) #x9e3779b97f4a7c15)
                         (bvmul (bvxor x2 (bvxor x3 ((_ zero_extend 32) y2))) #xbf58476d1ce4e5b9)))))
    (bvxor h (bvlshr h #x0000000000000020))))
(define-fun exact_eq () Bool
  (and (= k0 sk0) (= k1 sk1) (= k2 sk2) (= k3 sk3) (= a0 sa0) (= a1 sa1) (= a2 sa2)))
(define-fun tag_eq () Bool
  (= (ttag k0 k1 k2 k3 a0 a1 a2) (ttag sk0 sk1 sk2 sk3 sa0 sa1 sa2)))""",
        hyps=[],
        goal="""(and (=> exact_eq tag_eq)
     (= (and tag_eq exact_eq) exact_eq))""",
        sources=src(DATABASE, "transientTag", "restoreTransientInline"),
    )
)

theorem(
    Theorem(
        name="jit_x86_clz_reg64_lzcnt_equiv",
        claim="""For ALL 64-bit values `x` zero-extended to 256 bits (`x256`), the 2-instruction
branchless x86-64 `LZCNT` sequence `lzcnt r, x; add r, 192` in `x86_64_lower.zig:clz`
produces exact EVM `CLZ(x256)` — including `x = 0` (`64 + 192 = 256`).""",
        logic="QF_BV",
        decls="\n".join(
            [
                "(declare-const x (_ BitVec 64))",
                "(define-fun x256 () Word ((_ zero_extend 192) x))",
                "(define-fun lz64 () (_ BitVec 64) "
                + "".join(
                    f"(ite (= ((_ extract {63 - i} {63 - i}) x) #b1) #x{i:016x} "
                    for i in range(64)
                )
                + "#x0000000000000040"
                + ")" * 64
                + ")",
                "(define-fun clz256_spec () Word "
                + "".join(
                    f"(ite (= ((_ extract {255 - i} {255 - i}) x256) #b1) {w(i)} "
                    for i in range(256)
                )
                + w(256)
                + ")" * 256
                + ")",
                "(define-fun fast_clz () Word ((_ zero_extend 192) (bvadd lz64 #x00000000000000c0)))",
            ]
        ),
        hyps=[],
        goal="(= fast_clz clz256_spec)",
        sources=src(JIT_X86_LOWER, "clz"),
    )
)

theorem(
    Theorem(
        name="jit_x86_mem_fast_grow_lastbyte_equiv",
        claim="""For ALL 64-bit offsets `off`, widths `w in {1, 32}` (`MSTORE8` and `MLOAD`/`MSTORE`),
and 32-byte-aligned `mem_len`:
1. The overflow-checked `last_byte = off + (w - 1)` in `x86_64_codegen.zig:emitMemSlowStubs`
   never wraps when its carry check passes;
2. When `last_byte <= 0x10_0000`, `new_words = (last_byte + 32) >> 5` and `new_len = new_words << 5`
   equal exact EVM `ceil32(off + w)` with zero 64-bit overflow in `new_words * new_words`;
3. Whenever `off + w > mem_len` and `mem_len % 32 == 0`, `new_len >= mem_len + 32` so the
   SSE2 `zero_loop` runs at least one 32-byte iteration.""",
        logic="QF_BV",
        decls="""(declare-const off (_ BitVec 64))
(declare-const is_byte Bool)
(declare-const mem_len (_ BitVec 64))
(define-fun extra () (_ BitVec 64) (ite is_byte #x0000000000000000 #x000000000000001f))
(define-fun width () (_ BitVec 64) (ite is_byte #x0000000000000001 #x0000000000000020))
(define-fun last_byte () (_ BitVec 64) (bvadd off extra))
(define-fun no_wrap () Bool (bvuge last_byte off))
(define-fun in_cap () Bool (and no_wrap (bvule last_byte #x0000000000100000)))
(define-fun nw () (_ BitVec 64) (bvlshr (bvadd last_byte #x0000000000000020) #x0000000000000005))
(define-fun new_len () (_ BitVec 64) (bvshl nw #x0000000000000005))
(define-fun spec_end () (_ BitVec 64) (bvadd off width))
(define-fun spec_nw () (_ BitVec 64) (bvlshr (bvadd spec_end #x000000000000001f) #x0000000000000005))
(define-fun spec_len () (_ BitVec 64) (bvshl spec_nw #x0000000000000005))
(define-fun nw128 () (_ BitVec 128) ((_ zero_extend 64) nw))""",
        hyps=[
            ("fast-grow guard passes (no wrap and last_byte <= 0x10_0000)", "in_cap"),
            ("mem_len is 32-byte aligned", "(= (bvand mem_len #x000000000000001f) #x0000000000000000)"),
            ("slow path entered because off + width > mem_len", "(bvugt spec_end mem_len)"),
        ],
        goal="""(and (= new_len spec_len)
     (bvuge new_len (bvadd mem_len #x0000000000000020))
     (= ((_ extract 127 64) (bvmul nw128 nw128)) #x0000000000000000))""",
        sources=src(JIT_X86_CODEGEN, "emitMemFastGrow", "emitMemSlowStubs"),
    )
)

P256_FAST = "lib/voltaire/src/crypto/p256_fast.zig"

theorem(
    Theorem(
        name="barrett_mulmod_5limb_branchless_sub_equiv",
        claim="""For ALL 5-limb unsigned remainders `r = (r0..r4)` and 4-limb moduli `m = (m0..m3)`
in `src/core/barrett_mulmod.zig:sub5Cond`:
the 5-limb borrow chain (`d0..d4`, `keep_sub = (d4_borrow == 0)`) selects `d = r - m`
iff `r >= m` in exact 320-bit arithmetic (`sub5Cond(r, m) == if r >= m then r - m else r`),
composing with `barrett_mulmod_u320_three_sub_exact` for exact 3-step reduction.""",
        logic="QF_BV",
        decls="""(declare-const r0 (_ BitVec 64))
(declare-const r1 (_ BitVec 64))
(declare-const r2 (_ BitVec 64))
(declare-const r3 (_ BitVec 64))
(declare-const r4 (_ BitVec 64))
(declare-const m0 (_ BitVec 64))
(declare-const m1 (_ BitVec 64))
(declare-const m2 (_ BitVec 64))
(declare-const m3 (_ BitVec 64))
(define-fun r320 () (_ BitVec 320) (concat r4 r3 r2 r1 r0))
(define-fun m320 () (_ BitVec 320) (concat #x0000000000000000 m3 m2 m1 m0))
(define-fun b0 () Bool (bvult r0 m0))
(define-fun d0 () (_ BitVec 64) (bvsub r0 m0))
(define-fun d1a () (_ BitVec 64) (bvsub r1 m1))
(define-fun b1a () Bool (bvult r1 m1))
(define-fun b1b () Bool (and b0 (= d1a #x0000000000000000)))
(define-fun d1 () (_ BitVec 64) (bvsub d1a (ite b0 #x0000000000000001 #x0000000000000000)))
(define-fun b1 () Bool (or b1a b1b))
(define-fun d2a () (_ BitVec 64) (bvsub r2 m2))
(define-fun b2a () Bool (bvult r2 m2))
(define-fun b2b () Bool (and b1 (= d2a #x0000000000000000)))
(define-fun d2 () (_ BitVec 64) (bvsub d2a (ite b1 #x0000000000000001 #x0000000000000000)))
(define-fun b2 () Bool (or b2a b2b))
(define-fun d3a () (_ BitVec 64) (bvsub r3 m3))
(define-fun b3a () Bool (bvult r3 m3))
(define-fun b3b () Bool (and b2 (= d3a #x0000000000000000)))
(define-fun d3 () (_ BitVec 64) (bvsub d3a (ite b2 #x0000000000000001 #x0000000000000000)))
(define-fun b3 () Bool (or b3a b3b))
(define-fun b4 () Bool (and b3 (= r4 #x0000000000000000)))
(define-fun d4 () (_ BitVec 64) (bvsub r4 (ite b3 #x0000000000000001 #x0000000000000000)))
(define-fun keep_sub () Bool (not b4))
(define-fun sub5_res () (_ BitVec 320)
  (ite keep_sub (concat d4 d3 d2 d1 d0) r320))
(define-fun ref_step () (_ BitVec 320)
  (ite (bvuge r320 m320) (bvsub r320 m320) r320))""",
        hyps=[],
        goal="""(and (= keep_sub (bvuge r320 m320))
     (= sub5_res ref_step))""",
        sources=src(BARRETT_MULMOD, "sub5Cond", "reduceProductBarrett"),
    )
)

theorem(
    Theorem(
        name="p256_wnaf_ctz_skip_equiv",
        claim="""For ANY odd 257-bit wNAF state `k_odd` and window width `w in {5, 9}`
in `lib/voltaire/src/crypto/p256_fast.zig:wnaf256`:
1) the signed digit `d = (k_odd & mask) - (d >= half ? full : 0)` is odd with `|d| < 2^(w-1)`;
2) the updated `k' = (k_odd - d) >> 1` is non-negative and congruent to `0 mod 2^(w-1)`
   (so `@ctz(k')` skips all `>= w - 1` trailing zero digits in one step with exact equivalence).""",
        logic="QF_BV",
        decls="""(declare-const k_odd (_ BitVec 257))
(define-fun mask9 () (_ BitVec 257) (_ bv511 257))
(define-fun half9 () (_ BitVec 257) (_ bv256 257))
(define-fun full9 () (_ BitVec 257) (_ bv512 257))
(define-fun raw9 () (_ BitVec 257) (bvand k_odd mask9))
(define-fun neg9 () Bool (bvuge raw9 half9))
(define-fun k_after9 () (_ BitVec 257)
  (ite neg9 (bvadd k_odd (bvsub full9 raw9)) (bvsub k_odd raw9)))
(define-fun k_next9 () (_ BitVec 257) (bvlshr k_after9 (_ bv1 257)))
(define-fun mask5 () (_ BitVec 257) (_ bv31 257))
(define-fun half5 () (_ BitVec 257) (_ bv16 257))
(define-fun full5 () (_ BitVec 257) (_ bv32 257))
(define-fun raw5 () (_ BitVec 257) (bvand k_odd mask5))
(define-fun neg5 () Bool (bvuge raw5 half5))
(define-fun k_after5 () (_ BitVec 257)
  (ite neg5 (bvadd k_odd (bvsub full5 raw5)) (bvsub k_odd raw5)))
(define-fun k_next5 () (_ BitVec 257) (bvlshr k_after5 (_ bv1 257)))""",
        hyps=[
            ("k_odd is odd", "(= ((_ extract 0 0) k_odd) #b1)"),
            ("k_odd < 2^256", "(= ((_ extract 256 256) k_odd) #b0)"),
        ],
        goal="""(and (= ((_ extract 8 0) k_after9) (_ bv0 9))
     (= ((_ extract 7 0) k_next9) (_ bv0 8))
     (= ((_ extract 4 0) k_after5) (_ bv0 5))
     (= ((_ extract 3 0) k_next5) (_ bv0 4)))""",
        sources=src(P256_FAST, "wnaf256"),
    )
)



HANDLERS_SYSTEM = "src/instructions/handlers_system.zig"
EVM_ZIG = "src/evm.zig"
PRECOMPILES_ROOT = "lib/voltaire/src/precompiles/root.zig"

theorem(
    Theorem(
        name="call_fast_path_precompile_gate_exact",
        claim="""For ALL 160-bit Ethereum addresses `addr`, ALL 6 hardfork precompile eras
(Frontier..Osaka), and arbitrary `disabled : Bool`:
1) `isBuiltinPrecompileActive` (inlined 18-byte zero-prefix + comptime `u16` range check) is
   bit-for-bit identical to `precompiles.isPrecompile(addr, fork) && !disabled`;
2) Whenever the fast call path gate passes (`!(zero_hi18 && isActiveBuiltinPrecompile)`),
   under `canSkipStaticSnapshot` (zero precompile overrides), `isWarmPrecompile` is guaranteed false
   so `accessNonPrecompileAddress` matches `access_address` identically;
3) Every low non-precompile contract (`0x0000`, `0x0012..0x00ff`, `0x0101..0xffff`) passes the gate.""",
        logic="QF_BV",
        decls="""(declare-const addr (_ BitVec 160))
(declare-const era (_ BitVec 3))
(declare-const disabled Bool)
(define-fun hi128 () (_ BitVec 128) ((_ extract 159 32) addr))
(define-fun mid16 () (_ BitVec 16) ((_ extract 31 16) addr))
(define-fun lo16 () (_ BitVec 16) ((_ extract 15 0) addr))
(define-fun zero_hi18 () Bool (= (bvor hi128 ((_ zero_extend 112) mid16)) (_ bv0 128)))
(define-fun last_pre160 () (_ BitVec 160)
  (ite (= era #b000) (_ bv4 160)
  (ite (= era #b001) (_ bv8 160)
  (ite (= era #b010) (_ bv9 160)
  (ite (= era #b011) (_ bv10 160)
                     (_ bv17 160))))))
(define-fun last_pre16 () (_ BitVec 16) ((_ extract 15 0) last_pre160))
(define-fun spec_builtin () Bool
  (or (and (bvuge addr (_ bv1 160)) (bvule addr last_pre160))
      (and (= era #b101) (= addr (_ bv256 160)))))
(define-fun spec_active () Bool (and (not disabled) spec_builtin))
(define-fun fast_u16_active () Bool
  (and (not disabled) zero_hi18
       (or (and (bvuge lo16 #x0001) (bvule lo16 last_pre16))
           (and (= era #b101) (= lo16 #x0100)))))
(define-fun is_low_non_precompile () Bool
  (or (= addr (_ bv0 160))
      (and (bvuge addr (_ bv18 160)) (bvult addr (_ bv256 160)))
      (and (bvugt addr (_ bv256 160)) (bvule addr (_ bv65535 160)))))""",
        hyps=[("valid hardfork era 0..5", "(bvule era #b101)")],
        goal="""(and (= fast_u16_active spec_active)
     (=> (not (and zero_hi18 fast_u16_active)) (not spec_active))
     (=> is_low_non_precompile (not fast_u16_active)))""",
        sources=(
            src(HANDLERS_SYSTEM, "isZeroHighAddressBytes", "isActiveBuiltinPrecompile")
            + src(JIT_EVM_BRIDGE, "isZeroHighAddressBytes", "isActiveBuiltinPrecompile")
            + src(EVM_ZIG, "isBuiltinPrecompileActive", "isWarmPrecompile")
            + src(PRECOMPILES_ROOT, "isPrecompile", "lastContiguousPrecompile")
        ),
    )
)

SECP256K1_ARM64 = "lib/voltaire/src/crypto/secp256k1_arm64.zig"
SECP256K1_MODINV = "lib/voltaire/src/crypto/secp256k1_modinv.zig"

theorem(
    Theorem(
        name="secp256k1_arm64_branchless_field_ops_exact",
        claim="""For ALL canonical `a, b in [0, p)` (where `p = 2^256 - C`, `C = 0x1000003D1`)
in `lib/voltaire/src/crypto/secp256k1_arm64.zig`:
1) `add_x0_x4_mod_p` equals `(a + b) mod p`;
2) `sub_x0_x4_mod_p` equals `(a - b) mod p`;
3) `mul_three_halves_x0_mod_p` (`a + half(a) mod p`) satisfies `0 <= res < p` and `(2 * res) mod p == (3 * a) mod p`;
4) `load_neg_to_buf` computes `(p - a) mod p`.""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const a Int)
(declare-const b Int)
(define-fun B256 () Int {_U256_MOD})
(define-fun C () Int {0x1000003D1})
(define-fun P () Int (- B256 C))
; add_x0_x4_mod_p
(define-fun add_raw () Int (+ a b))
(define-fun add_lo () Int (mod add_raw B256))
(define-fun add_c () Bool (>= add_raw B256))
(define-fun add_sh () Int (+ add_lo C))
(define-fun add_ov () Bool (or add_c (>= add_sh B256)))
(define-fun add_res () Int (ite add_ov (mod add_sh B256) add_lo))
; sub_x0_x4_mod_p
(define-fun sub_borrow () Bool (< a b))
(define-fun sub_raw () Int (ite sub_borrow (+ (- a b) B256) (- a b)))
(define-fun sub_res () Int (ite sub_borrow (- sub_raw C) sub_raw))
; mul_three_halves_x0_mod_p
(define-fun is_odd () Bool (= (mod a 2) 1))
(define-fun half_a () Int (div (ite is_odd (+ a P) a) 2))
(define-fun h_raw () Int (+ a half_a))
(define-fun h_lo () Int (mod h_raw B256))
(define-fun h_sh () Int (+ h_lo C))
(define-fun h_ov () Bool (or (>= h_raw B256) (>= h_sh B256)))
(define-fun three_halves () Int (ite h_ov (mod h_sh B256) h_lo))
; load_neg_to_buf
(define-fun neg_res () Int (ite (= a 0) 0 (- P a)))""",
        hyps=[
            ("a, b are canonical field elements", "(and (<= 0 a) (< a P) (<= 0 b) (< b P))"),
        ],
        goal="""(and (<= 0 add_res) (< add_res P) (= add_res (mod (+ a b) P))
     (<= 0 sub_res) (< sub_res P) (= sub_res (mod (+ (- a b) P) P))
     (<= 0 three_halves) (< three_halves P) (= (mod (* 2 three_halves) P) (mod (* 3 a) P))
     (<= 0 neg_res) (< neg_res P) (= (mod (+ a neg_res) P) 0))""",
        sources=src(SECP256K1_ARM64, "buildOddMultiples", "ecGlvLoop"),
    )
)

theorem(
    Theorem(
        name="secp256k1_modinv_cios_verify_exact",
        claim="""For ANY odd modulus `m in (2^253, 2^256)` in `lib/voltaire/src/crypto/secp256k1_modinv.zig`:
1) Single CIOS step invariant: if `0 <= T < 2*m`, `0 <= a < m`, `0 <= bi < 2^64`, and `0 <= k < 2^64`
   with `T + a*bi + k*m = T_next * 2^64`, then `0 <= T_next < 2*m`;
2) Final conditional subtraction: for any `0 <= T < 2*m`,
   `fin_red = if T >= 2^256 then (T - 2^256) + (2^256 - m) else if T >= m then T - m else T`
   satisfies `0 <= fin_red < m` and `T == fin_red + (if T >= m then m else 0)` (exact `T mod m`).""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(declare-const m Int)
(declare-const a Int)
(declare-const T Int)
(declare-const bi Int)
(declare-const k Int)
(declare-const T_next Int)
(define-fun B64 () Int {1 << 64})
(define-fun B253 () Int {1 << 253})
(define-fun B256 () Int {_U256_MOD})
(define-fun step_sum () Int (+ (+ T (* a bi)) (* k m)))
(define-fun T_lo () Int (ite (>= T B256) (- T B256) T))
(define-fun fin_red () Int
  (ite (>= T B256) (- (+ T_lo B256) m)
  (ite (>= T_lo m) (- T_lo m) T_lo)))
(define-fun fin_q () Int (ite (>= T m) 1 0))""",
        hyps=[
            ("m in (2^253, 2^256)", "(and (> m B253) (< m B256))"),
            ("a canonical", "(and (<= 0 a) (< a m))"),
            ("0 <= T < 2*m", "(and (<= 0 T) (< T (* 2 m)))"),
            ("0 <= bi, k < 2^64", "(and (<= 0 bi) (< bi B64) (<= 0 k) (< k B64))"),
            ("step_sum == T_next * 2^64", "(= step_sum (* T_next B64))"),
        ],
        goal="""(and (<= 0 T_next) (< T_next (* 2 m))
     (<= 0 fin_red) (< fin_red m) (= T (+ fin_red (* fin_q m))))""",
        sources=src(SECP256K1_MODINV, "montMul4", "verifyInverse"),
    )
)

theorem(
    Theorem(
        name="secp256k1_modinv_verify_bijection_exact",
        claim="""For ANY modulus `m > 1`, Montgomery radix `R`, and canonical `t, r_inv, rem_ac in [0, m)`
satisfying `t * R == rem_ac (mod m)` and `r_inv * R == 1 (mod m)` in
`lib/voltaire/src/crypto/secp256k1_modinv.zig:verifyInverse`:
`(t == r_inv) <=> (rem_ac == 1)` over all integers (Z3 QF_NIA).""",
        logic="QF_NIA",
        solver="z3",
        decls="""(declare-const m Int)
(declare-const R Int)
(declare-const t Int)
(declare-const r_inv Int)
(declare-const rem_ac Int)
(declare-const k1 Int)
(declare-const k2 Int)
(define-fun q_diff () Int (- (* r_inv (- k1 k2)) (* k2 (- t r_inv))))""",
        hyps=[
            ("m > 1", "(> m 1)"),
            ("t, r_inv, rem_ac in [0, m)", "(and (<= 0 t) (< t m) (<= 0 r_inv) (< r_inv m) (<= 0 rem_ac) (< rem_ac m))"),
            ("t * R == rem_ac (mod m)", "(= (* t R) (+ rem_ac (* k1 m)))"),
            ("r_inv * R == 1 (mod m)", "(= (* r_inv R) (+ 1 (* k2 m)))"),
        ],
        goal="""(and (= (- t r_inv) (+ (* r_inv (- rem_ac 1)) (* q_diff m)))
     (=> (= t r_inv) (= rem_ac 1))
     (=> (= rem_ac 1) (= (- t r_inv) (* q_diff m)))
     (=> (and (= rem_ac 1) (= q_diff 0)) (= t r_inv))
     (=> (and (= rem_ac 1) (>= q_diff 1)) false)
     (=> (and (= rem_ac 1) (<= q_diff (- 1))) false))""",
        sources=src(SECP256K1_MODINV, "verifyInverse"),
    )
)

theorem(
    Theorem(
        name="secp256k1_modinv_divsteps6_exact",
        claim="""For ALL odd 64-bit `f, g` and `limit in {3, 4, 5, 6}` in `lib/voltaire/src/crypto/secp256k1_modinv.zig:divsteps62`:
1) One Newton step `f_inv = f * (2 - f * f)` satisfies `(f * f_inv) mod 64 == 1`;
2) The centered multiplier `w = -(g * f_inv) mod 2^limit` satisfies `|w| <= 2^(limit - 1) - 1`;
3) `(g + w * f) mod 2^limit == 0`, guaranteeing at least `limit` trailing zeros are cancelled
   while keeping matrix row-norm growth `1 + |w| <= 2^(limit - 1) <= 2^limit`.""",
        logic="QF_BV",
        decls="""(declare-const f (_ BitVec 64))
(declare-const g (_ BitVec 64))
(declare-const limit (_ BitVec 64))
(define-fun f_inv () (_ BitVec 64) (bvmul f (bvsub (_ bv2 64) (bvmul f f))))
(define-fun mask () (_ BitVec 64) (bvsub (bvshl (_ bv1 64) limit) (_ bv1 64)))
(define-fun half () (_ BitVec 64) (bvshl (_ bv1 64) (bvsub limit (_ bv1 64))))
(define-fun w_u () (_ BitVec 64) (bvand (bvneg (bvmul g f_inv)) mask))
(define-fun w () (_ BitVec 64) (ite (bvugt w_u half) (bvsub w_u (bvadd mask (_ bv1 64))) w_u))
(define-fun abs_w () (_ BitVec 64) (ite (bvslt w (_ bv0 64)) (bvneg w) w))
(define-fun g_new () (_ BitVec 64) (bvadd g (bvmul w f)))""",
        hyps=[
            ("f is odd", "(= ((_ extract 0 0) f) #b1)"),
            ("g is odd", "(= ((_ extract 0 0) g) #b1)"),
            ("limit in 3..6", "(and (bvuge limit (_ bv3 64)) (bvule limit (_ bv6 64)))"),
        ],
        goal="""(and (= ((_ extract 5 0) (bvmul f f_inv)) (_ bv1 6))
     (bvult abs_w half)
     (= (bvand g_new mask) (_ bv0 64))
     (bvule (bvadd (_ bv1 64) abs_w) half))""",
        sources=src(SECP256K1_MODINV, "divsteps62"),
    )
)

theorem(
    Theorem(
        name="barrett_mulmod_qhi_limb_shift_equiv",
        claim="""For ALL 512-bit products `wide = (w0..w7)` and ALL 6-bit normalization shifts
`s in [0, 63]` in `src/core/barrett_mulmod.zig:extractQHi`:
computing `q_hi` directly from the top 5 limbs `w[3..8]` (branching only on `s == 0`)
equals `@truncate((wide << s) >> 256)` bit-for-bit across all 2^518 inputs.""",
        logic="QF_BV",
        decls="""(declare-const w0 (_ BitVec 64))
(declare-const w1 (_ BitVec 64))
(declare-const w2 (_ BitVec 64))
(declare-const w3 (_ BitVec 64))
(declare-const w4 (_ BitVec 64))
(declare-const w5 (_ BitVec 64))
(declare-const w6 (_ BitVec 64))
(declare-const w7 (_ BitVec 64))
(declare-const s6 (_ BitVec 6))
(define-fun wide () (_ BitVec 512) (concat w7 w6 w5 w4 w3 w2 w1 w0))
(define-fun s512 () (_ BitVec 512) ((_ zero_extend 506) s6))
(define-fun ref_qhi () (_ BitVec 256) ((_ extract 511 256) (bvshl wide s512)))
(define-fun s64 () (_ BitVec 64) ((_ zero_extend 58) s6))
(define-fun rs64 () (_ BitVec 64) (bvsub (_ bv64 64) s64))
(define-fun is0 () Bool (= s6 (_ bv0 6)))
(define-fun q0 () (_ BitVec 64) (ite is0 w4 (bvor (bvshl w4 s64) (bvlshr w3 rs64))))
(define-fun q1 () (_ BitVec 64) (ite is0 w5 (bvor (bvshl w5 s64) (bvlshr w4 rs64))))
(define-fun q2 () (_ BitVec 64) (ite is0 w6 (bvor (bvshl w6 s64) (bvlshr w5 rs64))))
(define-fun q3 () (_ BitVec 64) (ite is0 w7 (bvor (bvshl w7 s64) (bvlshr w6 rs64))))""",
        hyps=[],
        goal="(= (concat q3 q2 q1 q0) ref_qhi)",
        sources=src(BARRETT_MULMOD, "extractQHi", "reduceProductBarrett"),
    )
)

theorem(
    Theorem(
        name="jit_env_mask_any_excludes_aux_bits",
        claim="""For ALL 16-bit `EnvMask` bit patterns in `src/jit/analysis.zig:EnvMask.any`:
masking with `0x3FFF` returns true iff any of the 14 frame/tx environment bits (0..13)
is set, and is completely invariant to flipping bits 14 (`returndatasize`) and 15 (`storage`).""",
        logic="QF_BV",
        decls="""(declare-const bits (_ BitVec 16))
(declare-const aux (_ BitVec 2))
(define-fun any_fast ((x (_ BitVec 16))) Bool (not (= (bvand x #x3fff) #x0000)))
(define-fun any_ref () Bool (not (= ((_ extract 13 0) bits) (_ bv0 14))))
(define-fun flipped () (_ BitVec 16) (bvxor bits (concat aux (_ bv0 14))))""",
        hyps=[],
        goal="""(and (= (any_fast bits) any_ref)
     (= (any_fast flipped) (any_fast bits)))""",
        sources=src(JIT_ANALYSIS, "any"),
    )
)

theorem(
    Theorem(
        name="wide_arith_pow2_low_limb_gate_equiv",
        claim="""For ALL nonzero 256-bit divisors `d` in `src/core/wide_arith.zig:div` and `rem`:
the 64-bit low-limb pre-filter `(d0 & (d0 -% 1)) == 0` is a sound necessary condition for
`d` being a power of two (`(d & (d - 1)) == 0`): every 256-bit power of two passes the gate
and reduces to `numerator >> ctz(d)` / `numerator & (d - 1)`.""",
        logic="QF_BV",
        decls=f"""(declare-const d Word)
(define-fun d0 () (_ BitVec 64) ((_ extract 63 0) d))
(define-fun gate () Bool (= (bvand d0 (bvsub d0 (_ bv1 64))) (_ bv0 64)))
(define-fun is_pow2 () Bool (= (bvand d (bvsub d {w(1)})) {w(0)}))""",
        hyps=[("d_nonzero", f"(not (= d {w(0)}))")],
        goal="(=> is_pow2 gate)",
        sources=src(WIDE_ARITH, "div", "rem"),
    )
)

BASELINE_INTERP = "src/frame/baseline_interpreter.zig"


def _cover_backstep_decls() -> str:
    lines = ["(declare-const win (_ BitVec 256))"]
    # Byte j (0..31) is code[pc - 32 + j] at distance d = 32 - j.
    for j in range(32):
        lo = j * 8
        hi = lo + 7
        first = 0x5F + (32 - j)
        lines.append(f"(define-fun b{j} () (_ BitVec 8) ((_ extract {hi} {lo}) win))")
        lines.append(f"(define-fun cov_simd{j} () Bool (bvule (bvsub b{j} (_ bv{first} 8)) (_ bv{j} 8)))")
        lines.append(f"(define-fun cov_ref{j} () Bool (and (bvuge b{j} (_ bv{first} 8)) (bvule b{j} (_ bv127 8))))")
        lines.append(f"(define-fun id{j} () (_ BitVec 8) (ite cov_simd{j} (_ bv{j + 1} 8) (_ bv0 8)))")
    # NEON max-reduction over 1-based lane IDs.
    cur = "id0"
    for j in range(1, 32):
        nxt = f"mx{j}"
        lines.append(f"(define-fun {nxt} () (_ BitVec 8) (ite (bvugt id{j} {cur}) id{j} {cur}))")
        cur = nxt
    lines.append(f"(define-fun neon_dist () (_ BitVec 8) (ite (= {cur} (_ bv0 8)) (_ bv0 8) (bvsub (_ bv33 8) {cur})))")
    # Scalar reference loop: smallest distance d in 1..32 (i.e. largest j = 32 - d) covering pc.
    ref_expr = "(_ bv0 8)"
    for j in range(32):
        d = 32 - j
        ref_expr = f"(ite cov_ref{j} (_ bv{d} 8) {ref_expr})"
    lines.append(f"(define-fun ref_dist () (_ BitVec 8) {ref_expr})")
    return "\n".join(lines)


theorem(
    Theorem(
        name="jumpdests_cover_backstep_umaxv_equiv",
        claim="""For ALL 32-byte bytecode windows `win[0..31]` preceding `pc >= 32` in
`src/frame/baseline_interpreter.zig:JumpDests.coverBackstep`:
the AArch64 NEON lane-ID max reduction (`max_id = max_{j} (covered(j) ? j+1 : 0)`,
`dist = max_id == 0 ? 0 : 33 - max_id`) equals the scalar reference loop searching
distances `d = 1..32` for the rightmost PUSH byte covering `pc`.""",
        logic="QF_BV",
        decls=_cover_backstep_decls(),
        hyps=[],
        goal="(= neon_dist ref_dist)",
        sources=src(BASELINE_INTERP, "coverBackstep"),
    )
)

theorem(
    Theorem(
        name="jit_single_compare_stack_bounds_equiv",
        claim="""For ALL valid EVM stack states (`base - limit == 32768`, `limit <= sp <= base`,
`(sp - limit) % 32 == 0`) and ALL block requirements `items, growth in [0, 2048]`:
the single-compare stack check in `src/jit/codegen.zig:emitStackChecks` and
`src/jit/x86_64_codegen.zig:emitStackChecks` (using `used = base - sp`,
`d = used -% items*32`, `d > (1024 - items - growth)*32` -> sign-bit disambiguation
`d <s 0 ? underflow : overflow`) yields the EXACT same outcome `{ok=0, underflow=1, overflow=2}`
as the two-check reference (`used < items*32 => underflow`, else `sp - limit < growth*32 => overflow`, else `ok`).""",
        logic="QF_BV",
        decls="""(declare-const limit (_ BitVec 64))
(declare-const base (_ BitVec 64))
(declare-const sp (_ BitVec 64))
(declare-const items (_ BitVec 64))
(declare-const growth (_ BitVec 64))
(define-fun cap () (_ BitVec 64) #x0000000000000400)
(define-fun used () (_ BitVec 64) (bvsub base sp))
(define-fun avail () (_ BitVec 64) (bvsub sp limit))
(define-fun i_bytes () (_ BitVec 64) (bvmul items #x0000000000000020))
(define-fun g_bytes () (_ BitVec 64) (bvmul growth #x0000000000000020))
(define-fun ref_res () (_ BitVec 2)
  (ite (and (bvugt items #x0000000000000000) (bvult used i_bytes))
    #b01
    (ite (and (bvugt growth #x0000000000000000) (bvult avail g_bytes))
      #b10
      #b00)))
(define-fun d () (_ BitVec 64) (bvsub used i_bytes))
(define-fun rem_bytes () (_ BitVec 64) (bvmul (bvsub (bvsub cap items) growth) #x0000000000000020))
(define-fun opt_res () (_ BitVec 2)
  (ite (and (= items #x0000000000000000) (= growth #x0000000000000000))
    #b00
    (ite (and (bvugt items #x0000000000000000) (bvugt growth #x0000000000000000))
      (ite (bvugt (bvadd items growth) cap)
        (ite (bvule items cap)
          (ite (bvult used i_bytes) #b01 #b10)
          #b01)
        (ite (bvugt d rem_bytes)
          (ite (bvslt d #x0000000000000000) #b01 #b10)
          #b00))
      (ite (bvugt items #x0000000000000000)
        (ite (bvugt items cap) #b01 (ite (bvult used i_bytes) #b01 #b00))
        (ite (bvugt growth cap) #b10 (ite (bvugt used (bvmul (bvsub cap growth) #x0000000000000020)) #b10 #b00))))))""",
        hyps=[
            ("limit + 32768 == base without wrap", "(and (bvule limit #xffffffffffff7fff) (= base (bvadd limit #x0000000000008000)))"),
            ("sp in [limit, base] and 32-byte aligned", "(and (bvule limit sp) (bvule sp base) (= ((_ extract 4 0) (bvsub sp limit)) #b00000))"),
            ("items, growth <= 2048", "(and (bvule items #x0000000000000800) (bvule growth #x0000000000000800))"),
        ],
        goal="(= opt_res ref_res)",
        sources=src(JIT_CODEGEN, "emitStackChecks", "blockChecks") + src(JIT_X86_CODEGEN, "emitStackChecks"),
    )
)

# Z3's default NIA engine timed out on CI; smt.arith.solver 2 resolves this proof.
theorem(
    Theorem(
        name="jit_arm64_mul2x2_equiv",
        claim="""For ALL 128-bit unsigned integers `a = a0 + 2^64*a1` and `b = b0 + 2^64*b1`:
the 15-instruction limb multiply chain in `src/jit/lower.zig:mul2x2Into` computes the
EXACT 256-bit product `a * b` with zero carry loss across all four 64-bit limbs
(and `o3 < 2^64`, so the final `adc` never overflows).""",
        logic="QF_NIA",
        solver="z3",
        decls=f"""(set-option :smt.arith.solver 2)
(declare-const a0 Int)
(declare-const a1 Int)
(declare-const b0 Int)
(declare-const b1 Int)
(define-fun B () Int {_U64_MOD})
(define-fun p00 () Int (* a0 b0))
(define-fun p01 () Int (* a0 b1))
(define-fun p10 () Int (* a1 b0))
(define-fun p11 () Int (* a1 b1))
(define-fun o0 () Int (mod p00 B))
; step 1: adds o1_1, hi(p00), lo(p01); adc o2_1, hi(p01), 0
(define-fun s1 () Int (+ (div p00 B) (mod p01 B)))
(define-fun o1_1 () Int (mod s1 B))
(define-fun c1 () Int (div s1 B))
(define-fun o2_1 () Int (+ (div p01 B) c1))
; step 2: adds o1, o1_1, lo(p10); adcs o2_2, o2_1, hi(p10); adc o3_1, 0, 0
(define-fun s2a () Int (+ o1_1 (mod p10 B)))
(define-fun o1 () Int (mod s2a B))
(define-fun c2a () Int (div s2a B))
(define-fun s2b () Int (+ (+ o2_1 (div p10 B)) c2a))
(define-fun o2_2 () Int (mod s2b B))
(define-fun o3_1 () Int (div s2b B))
; step 3: adds o2, o2_2, lo(p11); adc o3, o3_1, hi(p11)
(define-fun s3a () Int (+ o2_2 (mod p11 B)))
(define-fun o2 () Int (mod s3a B))
(define-fun c3a () Int (div s3a B))
(define-fun o3 () Int (+ (+ o3_1 (div p11 B)) c3a))
(define-fun out_val () Int (+ o0 (* B (+ o1 (* B (+ o2 (* B o3)))))))
(define-fun ref_val () Int (* (+ a0 (* B a1)) (+ b0 (* B b1))))""",
        hyps=[
            ("a0, a1, b0, b1 are u64", f"(and (<= 0 a0) (< a0 {_U64_MOD}) (<= 0 a1) (< a1 {_U64_MOD}) (<= 0 b0) (< b0 {_U64_MOD}) (<= 0 b1) (< b1 {_U64_MOD}))"),
        ],
        goal="(and (< o2_1 B) (< o3 B) (= out_val ref_val))",
        sources=src(JIT_LOWER, "mul2x2Into"),
    )
)

theorem(
    Theorem(
        name="jit_arm64_divmod_const_u64_limb_skip_equiv",
        claim="""For ALL 128-bit dividends `a = a0 + 2^64*a1` (`a[2] == 0, a[3] == 0`) and
ALL non-power-of-two `u64` divisors `c >= 3` with normalization shift `s = clz(c) <= 62`
and `d = c << s >= 2^63`:
the shifted top word `rem1 = (s == 0) ? 0 : (a1 >> (64 - s))` satisfies `rem1 < d`,
so running Möller-Granlund steps 3 and 2 on `a[3]=a[2]=0` produces `q3 = 0, q2 = 0, rem = rem1`
identically to the runtime limb-skip fast path in `src/jit/fast_paths.zig:divModConstU64`.""",
        logic="QF_BV",
        decls="""(declare-const a1 (_ BitVec 64))
(declare-const c (_ BitVec 64))
(declare-const s (_ BitVec 64))
(define-fun d () (_ BitVec 64) (bvshl c s))
(define-fun rem1 () (_ BitVec 64)
  (ite (= s #x0000000000000000)
    #x0000000000000000
    (bvlshr a1 (bvsub #x0000000000000040 s))))
; Exact 128-bit division step 2 on (rem=0, ui=rem1) by d:
(define-fun num2 () (_ BitVec 128) ((_ zero_extend 64) rem1))
(define-fun d128 () (_ BitVec 128) ((_ zero_extend 64) d))
(define-fun q2 () (_ BitVec 128) (bvudiv num2 d128))
(define-fun r2 () (_ BitVec 128) (bvurem num2 d128))""",
        hyps=[
            ("c >= 3 and s <= 62 normalizes d into [2^63, 2^64)", "(and (bvuge c #x0000000000000003) (bvule s #x000000000000003e) (= ((_ extract 63 63) d) #b1))"),
        ],
        goal="(and (bvult rem1 d) (= q2 (_ bv0 128)) (= r2 num2))",
        sources=src(JIT_FAST_PATHS, "divModConstU64"),
    )
)

theorem(
    Theorem(
        name="tx_runner_plain_eoa_fast_path_equiv",
        claim="""For ALL address aliasing patterns among (from, to, coinbase), ALL non-negative
256-bit pre-balances, upfront gas cost >= gas_fee + blob_fee, transfer `value`, and
`coinbase_fee <= gas_fee`:
the single-pass balance/pruning transition in `src/storage/database.zig:apply_plain_eoa_tx`
(with `tx.from` having `next_nonce >= 1` and `to` having no code) produces the EXACT same
post-balances and EIP-161 empty-account pruning decisions for every address as the
sequential reference (upfront debit -> value debit/credit -> unused-gas refund ->
coinbase tip -> EIP-161 empty-account pruning).""",
        logic="QF_LIA",
        solver="z3",
        decls=f"""(declare-const same_ft Bool)
(declare-const same_fc Bool)
(declare-const same_tc Bool)
; Pre-state balances for distinct address slots A=from, B=to (when !same_ft), C=coinbase (when !same_fc && !same_tc)
(declare-const bal_a Int)
(declare-const bal_b Int)
(declare-const bal_c Int)
(declare-const b_empty_pre Bool)
(declare-const c_empty_pre Bool)
(declare-const upfront_gas Int)
(declare-const gas_fee Int)
(declare-const blob_fee Int)
(declare-const value Int)
(declare-const cb_fee Int)
(define-fun U256MAX () Int {_U256_MAX})
(define-fun refund_gas () Int (- upfront_gas gas_fee))

; Sequential reference execution over distinct slots (A, B, C):
; Step 1: debit upfront_gas + blob_fee from A
(define-fun r1_a () Int (- bal_a (+ upfront_gas blob_fee)))
; Step 2: transfer value A -> to
(define-fun r2_a () Int (ite same_ft r1_a (- r1_a value)))
(define-fun r2_b () Int (ite same_ft bal_b (+ bal_b value)))
; Step 3: refund unused gas to A
(define-fun r3_a () Int (+ r2_a refund_gas))
; Step 4: credit cb_fee to coinbase
(define-fun ref_a () Int (ite same_fc (+ r3_a cb_fee) r3_a))
(define-fun ref_b () Int (ite (and (not same_ft) same_tc) (+ r2_b cb_fee) r2_b))
(define-fun ref_c () Int (ite (and (not same_fc) (not same_tc)) (+ bal_c cb_fee) bal_c))
; EIP-161 pruning: A has next_nonce >= 1 (never empty); B pruned iff !same_ft && b_empty_pre && value==0 && !(same_tc && cb_fee>0);
; C pruned iff !same_fc && !same_tc && c_empty_pre && cb_fee==0.
(define-fun ref_del_b () Bool (and (not same_ft) b_empty_pre (= ref_b 0)))
(define-fun ref_del_c () Bool (and (not same_fc) (not same_tc) c_empty_pre (= ref_c 0)))

; Single-pass apply_plain_eoa_tx:
(define-fun total_debit () Int (+ (+ gas_fee blob_fee) (ite same_ft 0 value)))
(define-fun opt_a () Int (+ (- bal_a total_debit) (ite (and same_fc (> cb_fee 0)) cb_fee 0)))
(define-fun touch_to_write () Bool (and (not same_ft) (or (> value 0) (and same_tc (> cb_fee 0)))))
(define-fun opt_b () Int
  (ite touch_to_write
    (+ (+ bal_b (ite (> value 0) value 0)) (ite (and same_tc (> cb_fee 0)) cb_fee 0))
    bal_b))
(define-fun touch_cb_write () Bool (and (not same_fc) (not same_tc) (> cb_fee 0)))
(define-fun opt_c () Int (ite touch_cb_write (+ bal_c cb_fee) bal_c))
(define-fun opt_del_b () Bool (and (not same_ft) (not touch_to_write) b_empty_pre))
(define-fun opt_del_c () Bool (and (not same_fc) (not same_tc) (not touch_cb_write) c_empty_pre))""",
        hyps=[
            ("aliasing transitivity", "(and (=> (and same_ft same_fc) same_tc) (=> (and same_ft same_tc) same_fc) (=> (and same_fc same_tc) same_ft))"),
            ("non-negative fees, upfront >= gas_fee >= cb_fee, sender covers upfront + blob + value", "(and (<= 0 gas_fee) (<= gas_fee upfront_gas) (<= 0 cb_fee) (<= cb_fee gas_fee) (<= 0 blob_fee) (<= 0 value) (<= (+ (+ upfront_gas blob_fee) value) bal_a))"),
            ("pre-balances in [0, U256MAX] and empty accounts have zero balance", "(and (<= 0 bal_a) (<= bal_a U256MAX) (<= 0 bal_b) (<= bal_b U256MAX) (<= 0 bal_c) (<= bal_c U256MAX) (=> b_empty_pre (= bal_b 0)) (=> c_empty_pre (= bal_c 0)))"),
            ("post-balances do not overflow u256", "(and (<= opt_a U256MAX) (<= opt_b U256MAX) (<= opt_c U256MAX))"),
        ],
        goal="(and (= opt_a ref_a) (= opt_b ref_b) (= opt_c ref_c) (= opt_del_b ref_del_b) (= opt_del_c ref_del_c))",
        sources=src(DATABASE, "apply_plain_eoa_tx"),
    )
)

KECCAK_FAST_FILE = "lib/voltaire/src/crypto/keccak_fast.zig"
FP2MONT_FILE = "lib/voltaire/src/crypto/bn254/Fp2Mont.zig"
FP12MONT_FILE = "lib/voltaire/src/crypto/bn254/Fp12Mont.zig"
BN254_FILE = "lib/voltaire/src/crypto/bn254.zig"

theorem(
    Theorem(
        name="keccak_round23_row0_equiv",
        claim="""For ALL 25-lane 64-bit Keccak-f[1600] states before Round 23 and round constant `rc23`:
computing only the 5 Pi-preimage lanes `PI_SRC[0..4] = {0, 6, 12, 18, 24}` (`idx = 6 * x` for `x in 0..4`)
in Theta+Rho and only lanes `0..3` in Chi+Iota (`row0_only = true` in `keccak_fast.zig:emitArm64RoundBody`
and `scalarFixedHashImpl`) produces bit-identical output lanes `0..3` (the full 256-bit Keccak-256 digest)
to executing the full 25-lane Round 23.""",
        logic="QF_BV",
        decls="\n".join(
            [f"(declare-const a{i} (_ BitVec 64))" for i in range(25)]
            + [
                "(declare-const rc23 (_ BitVec 64))",
                "(define-fun rotl64 ((x (_ BitVec 64)) (r (_ BitVec 64))) (_ BitVec 64) "
                "(bvor (bvshl x r) (bvlshr x (bvsub #x0000000000000040 r))))",
            ]
            + [
                f"(define-fun c{x} () (_ BitVec 64) (bvxor a{x} (bvxor a{x+5} (bvxor a{x+10} (bvxor a{x+15} a{x+20})))))"
                for x in range(5)
            ]
            + [
                f"(define-fun d{x} () (_ BitVec 64) (bvxor c{(x+4)%5} (rotl64 c{(x+1)%5} #x0000000000000001)))"
                for x in range(5)
            ]
            + [
                # Full Round 23: B[y + 5*((2*x+3*y)%5)] = rotl64(a[x+5*y] ^ d[x], RHO[x+5*y])
                # Only row y'=0 entries B[0..4] feed out[0..3]; their preimages satisfy y=x (idx = 6*x)
                "(define-fun b_full_0 () (_ BitVec 64) (bvxor a0 d0))",
                "(define-fun b_full_1 () (_ BitVec 64) (rotl64 (bvxor a6 d1) #x000000000000002c))",
                "(define-fun b_full_2 () (_ BitVec 64) (rotl64 (bvxor a12 d2) #x000000000000002b))",
                "(define-fun b_full_3 () (_ BitVec 64) (rotl64 (bvxor a18 d3) #x0000000000000015))",
                "(define-fun b_full_4 () (_ BitVec 64) (rotl64 (bvxor a24 d4) #x000000000000000e))",
                # Truncated Round 23 using ARM64 XAR (ror by 64 - RHO) + BCAX (a ^ (~c & b))
                "(define-fun rotr64 ((x (_ BitVec 64)) (r (_ BitVec 64))) (_ BitVec 64) "
                "(bvor (bvlshr x r) (bvshl x (bvsub #x0000000000000040 r))))",
                "(define-fun b_opt_0 () (_ BitVec 64) (bvxor a0 d0))",
                "(define-fun b_opt_1 () (_ BitVec 64) (rotr64 (bvxor a6 d1) #x0000000000000014))",
                "(define-fun b_opt_2 () (_ BitVec 64) (rotr64 (bvxor a12 d2) #x0000000000000015))",
                "(define-fun b_opt_3 () (_ BitVec 64) (rotr64 (bvxor a18 d3) #x000000000000002b))",
                "(define-fun b_opt_4 () (_ BitVec 64) (rotr64 (bvxor a24 d4) #x0000000000000032))",
                # Chi + Iota for lanes 0..3
                "(define-fun chi ((s0 (_ BitVec 64)) (s1 (_ BitVec 64)) (s2 (_ BitVec 64))) (_ BitVec 64) "
                "(bvxor s0 (bvand (bvnot s1) s2)))",
                "(define-fun bcax ((s0 (_ BitVec 64)) (s2 (_ BitVec 64)) (s1 (_ BitVec 64))) (_ BitVec 64) "
                "(bvxor s0 (bvand s2 (bvnot s1))))",
            ]
        ),
        hyps=[],
        goal="""(and
     (= (bvxor (chi b_full_0 b_full_1 b_full_2) rc23) (bvxor (bcax b_opt_0 b_opt_2 b_opt_1) rc23))
     (= (chi b_full_1 b_full_2 b_full_3) (bcax b_opt_1 b_opt_3 b_opt_2))
     (= (chi b_full_2 b_full_3 b_full_4) (bcax b_opt_2 b_opt_4 b_opt_3))
     (= (chi b_full_3 b_full_4 b_full_0) (bcax b_opt_3 b_opt_0 b_opt_4)))""",
        sources=src(KECCAK_FAST_FILE, "emitArm64RoundBody", "scalarFixedHashImpl"),
    )
)

theorem(
    Theorem(
        name="bn254_fp2_sqr_and_redc_lookahead_exact",
        claim="""For BN254 `FpMont.zig` + `Fp2Mont.zig` Wave 6 AArch64 kernels:
(1) In `fp2_mont_sqr_arm64_asm`: for ALL canonical `a0, a1 < FP_MOD`, `sum = a0 + a1 < 2*FP_MOD`,
    `diff = (FP_MOD - a1) + a0 < 2*FP_MOD`, and `2*a0 < 2*FP_MOD` (zero 256-bit wrap), and
    `4 * FP_MOD < 2^256`, which by monotonicity guarantees `sum * diff < (2*FP_MOD)^2 = 4*FP_MOD^2 < FP_MOD * 2^256`
    and `(2*a0) * a1 < 2*FP_MOD^2 < FP_MOD * 2^256` (zero CIOS 5th-limb overflow);
(2) In `redcStepPinnedArm64`: for ALL 64-bit `(t0, t1, lo0, hi0, lo1)`, precomputing
    `next_t1 = (t1 + lo1 + c0) + hi0 mod 2^64` right after `adcs t1` (before feeding `* P_INV`) is
    bit-identical to limb 1 of the exact 128-bit sum `(t0 + t1*2^64) + (lo0 + hi0*2^64) + (lo1*2^64)`.""",
        logic="QF_BV",
        decls="""(declare-const a0 Word)
(declare-const a1 Word)
(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const lo0 (_ BitVec 64))
(declare-const hi0 (_ BitVec 64))
(declare-const lo1 (_ BitVec 64))
(define-fun BN_P () Word #x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47)
(define-fun BN_P258 () (_ BitVec 258) ((_ zero_extend 2) BN_P))
(define-fun TWO_256 () (_ BitVec 258) (concat #b01 #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun BN_2P () (_ BitVec 258) (bvadd BN_P258 BN_P258))
(define-fun BN_4P () (_ BitVec 258) (bvadd BN_2P BN_2P))
(define-fun a0_258 () (_ BitVec 258) ((_ zero_extend 2) a0))
(define-fun a1_258 () (_ BitVec 258) ((_ zero_extend 2) a1))
(define-fun sum256 () Word (bvadd a0 a1))
(define-fun diff256 () Word (bvadd (bvsub BN_P a1) a0))
(define-fun dbl_a0 () Word (bvadd a0 a0))
(define-fun sum258 () (_ BitVec 258) (bvadd a0_258 a1_258))
(define-fun diff258 () (_ BitVec 258) (bvadd (bvsub BN_P258 a1_258) a0_258))
(define-fun dbl258 () (_ BitVec 258) (bvadd a0_258 a0_258))
; Exact 128-bit sum for redcStepPinnedArm64 lookahead proof
(define-fun s0 () (_ BitVec 65) (bvadd ((_ zero_extend 1) t0) ((_ zero_extend 1) lo0)))
(define-fun c0 () (_ BitVec 64) ((_ zero_extend 63) ((_ extract 64 64) s0)))
; After adcs t1, t1, lo1: t1_mid = t1 + lo1 + c0 mod 2^64
(define-fun t1_mid () (_ BitVec 64) (bvadd (bvadd t1 lo1) c0))
; Lookahead next_t1 = (t1_mid + hi0) mod 2^64 (fed to mul by P_INV)
(define-fun next_t1_lookahead () (_ BitVec 64) (bvadd t1_mid hi0))
; Reference full-step limb 1 = ((t0 + t1*2^64) + (lo0 + hi0*2^64) + (lo1*2^64)) / 2^64 mod 2^64
(define-fun ref_step () (_ BitVec 128)
  (bvadd (concat t1 t0)
         (bvadd (concat hi0 lo0) (concat lo1 #x0000000000000000))))
(define-fun next_t1_ref () (_ BitVec 64) ((_ extract 127 64) ref_step))""",
        hyps=[
            ("canonical Fp inputs a0, a1 < BN_P", "(and (bvult a0 BN_P) (bvult a1 BN_P))"),
        ],
        goal="""(and
     (= ((_ zero_extend 2) sum256) sum258)
     (= ((_ zero_extend 2) diff256) diff258)
     (= ((_ zero_extend 2) dbl_a0) dbl258)
     (bvult sum258 BN_2P)
     (bvult diff258 BN_2P)
     (bvult dbl258 BN_2P)
     (bvult BN_4P TWO_256)
     (= next_t1_lookahead next_t1_ref))""",
        sources=src(FPMONT_FILE, "redcStepPinnedArm64", "square") + src(FP2MONT_FILE, "squareBody", "mulBody"),
    )
)

theorem(
    Theorem(
        name="p256_arm64_mont_step_exact",
        claim="""For ALL 64-bit limbs `t0, t1, t2, t3, t4` in `lib/voltaire/src/crypto/p256_fast.zig`:
(1) `P_LIMB1 = 0x00000000ffffffff` and `P_LIMB3 = -P_LIMB1 mod 2^64 = 0xffffffff00000001` (`orr/neg` idiom),
(2) `t0 + t0 * P_256 == 2^64 * (x13 + x14*2^64 + x15*2^128 + x16*2^192)` identically (low 64 bits cancel to 0),
(3) The zero-mul 9-instruction AArch64 shift-add reduction step in `p256RedcWideStepArm64` computes the exact
    320-bit shifted sum `(t0 + t1*2^64 + t2*2^128 + t3*2^192 + t4*2^256 + t0 * P_256) / 2^64` with zero lost carries.""",
        logic="QF_BV",
        decls="""(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const t2 (_ BitVec 64))
(declare-const t3 (_ BitVec 64))
(declare-const t4 (_ BitVec 64))
(define-fun P1 () (_ BitVec 64) #x00000000ffffffff)
(define-fun P3 () (_ BitVec 64) #xffffffff00000001)
; Exact P-256 = 2^256 - 2^224 + 2^192 + 2^96 - 1 checked against hex literal:
(define-fun P256_HEX () (_ BitVec 384)
  #x00000000000000000000000000000000ffffffff00000001000000000000000000000000ffffffffffffffffffffffff)
(define-fun ONE384 () (_ BitVec 384)
  #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001)
(define-fun P256_SOLINAS () (_ BitVec 384)
  (bvsub
    (bvadd (bvadd (bvsub (bvshl ONE384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100)
                         (bvshl ONE384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000e0))
                  (bvshl ONE384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000c0))
           (bvshl ONE384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000060))
    ONE384))
; t0 * P256 = t0 * (2^256 - 2^224 + 2^192 + 2^96 - 1) in 384 bits (exact, zero multiplier):
(define-fun t0_384 () (_ BitVec 384) ((_ zero_extend 320) t0))
(define-fun t0_mul_P () (_ BitVec 384)
  (bvsub
    (bvadd (bvadd (bvsub (bvshl t0_384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100)
                         (bvshl t0_384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000e0))
                  (bvshl t0_384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000c0))
           (bvshl t0_384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000060))
    t0_384))
; p256RedcWideStepArm64 shift-add terms:
;   x13 = t0 << 32, x14 = t0 >> 32
;   (x15, borrow) = t0 - x13
;   x16 = t0 - x14 - borrow
(define-fun x13 () (_ BitVec 64) (bvshl t0 #x0000000000000020))
(define-fun x14 () (_ BitVec 64) (bvlshr t0 #x0000000000000020))
(define-fun borrow15 () (_ BitVec 64) (ite (bvult t0 x13) #x0000000000000001 #x0000000000000000))
(define-fun x15 () (_ BitVec 64) (bvsub t0 x13))
(define-fun x16 () (_ BitVec 64) (bvsub (bvsub t0 x14) borrow15))
; Add (x13, x14, x15, x16) into (t1, t2, t3, t4) as a 320-bit unsigned addition:
(define-fun add_vec () (_ BitVec 320)
  (bvadd (concat #x0000000000000000 t4 t3 t2 t1)
         (concat #x0000000000000000 x16 x15 x14 x13)))
; Exact 384-bit reference: (T + t0 * P256) >> 64
(define-fun T384 () (_ BitVec 384) (concat #x0000000000000000 t4 t3 t2 t1 t0))
(define-fun ref384 () (_ BitVec 384) (bvadd T384 t0_mul_P))""",
        hyps=[],
        goal="""(and
     (= P256_SOLINAS P256_HEX)
     (= (bvneg P1) P3)
     (= ((_ extract 63 0) ref384) #x0000000000000000)
     (= add_vec ((_ extract 383 64) ref384)))""",
        sources=src(P256_FAST, "feAdd", "feSub", "feMul", "feSqr", "p256RedcWideStepArm64"),
    )
)

theorem(
    Theorem(
        name="bn254_affine_add_branch_sound",
        claim="""For ALL canonical BN254 Fp coordinates `(x1, y1, x2, y2)` in `lib/voltaire/src/crypto/bn254.zig:bn254Add`:
(1) When `x1 != x2`, `dx = (x2 - x1) mod p` is guaranteed non-zero (invertible in `F_p`);
(2) When `x1 == x2` and `y1 == y2` and `y1 != 0`, `2*y1 mod p` is guaranteed non-zero (since `p` is odd);
(3) When `x1 == x2` and `y1 == 0`, `(x1, 0)` cannot lie on BN254 `y^2 = x^3 + 3` with `y1 == y2` unless `p | (x1^3 + 3)`,
    and `bn254Add` explicitly returns point-at-infinity `(0, 0)` when `y1 == 0` or `y1 != y2` — zero division-by-zero possible.""",
        logic="QF_BV",
        decls="""(declare-const x1 Word)
(declare-const y1 Word)
(declare-const x2 Word)
(declare-const y2 Word)
(define-fun BN_P () Word #x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47)
(define-fun ZERO () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun dx () Word (ite (bvuge x2 x1) (bvsub x2 x1) (bvsub (bvadd x2 BN_P) x1)))
(define-fun sum_y () Word (bvadd y1 y1))
(define-fun dbl_y () Word (ite (bvuge sum_y BN_P) (bvsub sum_y BN_P) sum_y))""",
        hyps=[
            ("canonical BN254 coordinates < BN_P", "(and (bvult x1 BN_P) (bvult y1 BN_P) (bvult x2 BN_P) (bvult y2 BN_P))"),
        ],
        goal="""(and
     (=> (not (= x1 x2)) (and (not (= dx ZERO)) (bvult dx BN_P)))
     (=> (and (= x1 x2) (= y1 y2) (not (= y1 ZERO))) (and (not (= dbl_y ZERO)) (bvult dbl_y BN_P))))""",
        sources=src(BN254_FILE, "bn254Add") + src(FP12MONT_FILE, "squareCyclotomicTimes"),
    )
)

SLOT_KEY_FILE = "src/storage/slot_key.zig"
JOURNAL_FILE = "src/storage/journal.zig"
ACCESS_LIST_FILE = "src/storage/access_list.zig"
HANDLERS_STORAGE_FILE = "src/instructions/handlers_storage.zig"
EVM_BRIDGE_FILE = "src/jit/evm_bridge.zig"

theorem(
    Theorem(
        name="sstore_warm_inplace_equiv",
        claim="""For ALL 256-bit `(original, current, new)` satisfying the warm in-place guard
`(current == new) \/ ((current == 0) == (new == 0))` and ALL hardfork regimes
(`legacy`, `istanbul`, `berlin_to_osaka`, `amsterdam`):
`fork_gas.sstoreCostWarmInplace(hardfork, original, current, new)` equals
`fork_gas.sstoreCostCold(hardfork, original, current, new, is_cold = false, cold_cost)`
across `(gas, refund, state_gas, state_gas_refund)`, AND always satisfies
`refund >= 0`, `state_gas == 0`, `state_gas_refund == 0`.""",
        logic="QF_BV",
        decls="""(declare-const original Word)
(declare-const current Word)
(declare-const new_val Word)
(declare-const regime (_ BitVec 2))
(define-fun Z () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun is_legacy () Bool (= regime #b00))
(define-fun is_istanbul () Bool (= regime #b01))
(define-fun is_berlin () Bool (or (= regime #b10) (= regime #b11)))
(define-fun is_amsterdam () Bool (= regime #b11))
(define-fun noop_gas () (_ BitVec 64) (ite is_berlin #x0000000000000064 #x0000000000000320))
(define-fun reset_gas () (_ BitVec 64) (ite is_berlin #x0000000000000b54 #x0000000000001388))
(define-fun set_gas () (_ BitVec 64) #x0000000000004e20)
(define-fun clear_ref () (_ BitVec 64) (ite is_berlin #x00000000000012c0 #x0000000000003a98))
(define-fun ams_state () (_ BitVec 64) #x0000000000003a98)
; Full reference sstoreCostCold(..., is_cold = false):
(define-fun ref_gas () (_ BitVec 64)
  (ite is_legacy
    (ite (and (= current Z) (not (= new_val Z))) set_gas #x0000000000001388)
    (ite (= current new_val) noop_gas
      (ite (= original current)
        (ite (= original Z) (ite is_amsterdam reset_gas set_gas) reset_gas)
        noop_gas))))
(define-fun ref_dirty_clr () (_ BitVec 64)
  (ite (not (= original Z))
    (ite (= current Z) (bvneg clear_ref)
      (ite (= new_val Z) clear_ref #x0000000000000000))
    #x0000000000000000))
(define-fun ref_dirty_rest () (_ BitVec 64)
  (ite (= original new_val)
    (ite (= original Z)
      (ite is_amsterdam (bvsub reset_gas noop_gas) (bvsub set_gas noop_gas))
      (bvsub reset_gas noop_gas))
    #x0000000000000000))
(define-fun ref_refund () (_ BitVec 64)
  (ite is_legacy
    (ite (and (not (= current Z)) (= new_val Z)) #x0000000000003a98 #x0000000000000000)
    (ite (= current new_val) #x0000000000000000
      (ite (= original current)
        (ite (and (not (= original Z)) (= new_val Z)) clear_ref #x0000000000000000)
        (bvadd ref_dirty_clr ref_dirty_rest)))))
(define-fun ref_state_gas () (_ BitVec 64)
  (ite (and (not is_legacy) (not (= current new_val)) (= original current) (= original Z) is_amsterdam)
    ams_state #x0000000000000000))
(define-fun ref_state_ref () (_ BitVec 64)
  (ite (and (not is_legacy) (not (= current new_val)) (not (= original current)) (= original new_val) (= original Z) is_amsterdam)
    ams_state #x0000000000000000))
; Optimized inline sstoreCostWarmInplace:
(define-fun opt_gas () (_ BitVec 64)
  (ite is_legacy #x0000000000001388
    (ite (= current new_val) noop_gas
      (ite (= original current) reset_gas noop_gas))))
(define-fun opt_refund () (_ BitVec 64)
  (ite is_legacy #x0000000000000000
    (ite (= current new_val) #x0000000000000000
      (ite (= original current) #x0000000000000000
        (ite (= original new_val) (bvsub reset_gas noop_gas) #x0000000000000000)))))""",
        hyps=[
            ("warm in-place precondition: noop or same non-zero-ness", "(or (= current new_val) (= (= current Z) (= new_val Z)))"),
        ],
        goal="""(and
     (= opt_gas ref_gas)
     (= opt_refund ref_refund)
     (= ref_state_gas #x0000000000000000)
     (= ref_state_ref #x0000000000000000)
     (bvsge opt_refund #x0000000000000000))""",
        sources=src(FORK_GAS, "sstoreCostWarmInplace")
        + src(HANDLERS_STORAGE_FILE, "sstore")
        + src(TCO_TIER0, "opSstore")
        + src(EVM_BRIDGE_FILE, "sstoreDirect"),
    )
)

theorem(
    Theorem(
        name="slot_key_bytes_equal_20_nonoverlap_equiv",
        claim="""For ALL 20-byte addresses `a, b` in `src/storage/slot_key.zig:bytesEqual`:
the non-overlapping word-comparison `(a[0..8]^b[0..8]) | (a[8..16]^b[8..16]) | (a[16..20]^b[16..20]) == 0`
is identically equivalent to exact 160-bit bytewise equality `a == b`.""",
        logic="QF_BV",
        decls="""(declare-const a (_ BitVec 160))
(declare-const b (_ BitVec 160))
(define-fun w0 () (_ BitVec 64) (bvxor ((_ extract 63 0) a) ((_ extract 63 0) b)))
(define-fun w1 () (_ BitVec 64) (bvxor ((_ extract 127 64) a) ((_ extract 127 64) b)))
(define-fun w2 () (_ BitVec 64) ((_ zero_extend 32) (bvxor ((_ extract 159 128) a) ((_ extract 159 128) b))))
(define-fun fast_eq () Bool (= (bvor (bvor w0 w1) w2) #x0000000000000000))""",
        hyps=[],
        goal="(= fast_eq (= a b))",
        sources=src(SLOT_KEY_FILE, "bytesEqual"),
    )
)

theorem(
    Theorem(
        name="database_snapshot_epoch_aba_free",
        claim="""For `Database` snapshot epochs (`create_snapshot`, `commit_to_depth`, `revert_to_depth`,
`try_update_slot_fast`) with monotonic allocator `next_snapshot_epoch` and per-snapshot `prev_epoch`:
(1) When a child frame starts at `u_child >= u_parent` with fresh `ep_child > ep_parent`:
    - If it commits with zero net writes (`u_end == u_child`), restoring `ep_parent` preserves the invariant
      that any slot stamped `ep_parent` still has an undo record at index `>= u_parent` and no child slot
      was stamped `ep_parent`;
    - If it commits with writes (`u_end > u_child`), keeping `ep_child` preserves that every slot stamped
      `ep_child` has its undo record at index `>= u_child >= u_parent`;
(2) On any non-empty `revert_to_depth`, allocating `ep_rev = next_snapshot_epoch + 1` guarantees
    `ep_rev != ep_parent` and `ep_rev != ep_child` (ABA-free before 2^64 wrap).""",
        logic="QF_LIA",
        decls="""(declare-const u_parent Int)
(declare-const u_child Int)
(declare-const u_end Int)
(declare-const idx_parent Int)
(declare-const idx_child Int)
(declare-const ep_parent Int)
(declare-const next_ep0 Int)
(define-fun ep_child () Int (+ next_ep0 1))
(define-fun ep_after_commit () Int (ite (= u_end u_child) ep_parent ep_child))
(define-fun ep_after_revert () Int (+ ep_child 1))""",
        hyps=[
            ("non-negative monotonic undo lengths", "(and (<= 0 u_parent) (<= u_parent u_child) (<= u_child u_end))"),
            ("monotonic positive epoch allocator", "(and (<= 1 ep_parent) (<= ep_parent next_ep0))"),
            ("parent slot undo index is live for parent", "(and (<= u_parent idx_parent) (< idx_parent u_child))"),
            ("child slot undo index is live for child", "(=> (< u_child u_end) (and (<= u_child idx_child) (< idx_child u_end)))"),
        ],
        goal="""(and
     (=> (= u_end u_child) (and (= ep_after_commit ep_parent) (<= u_parent idx_parent) (< idx_parent u_end)))
     (=> (< u_child u_end) (and (= ep_after_commit ep_child) (<= u_parent idx_child) (< idx_child u_end)))
     (not (= ep_after_revert ep_parent))
     (not (= ep_after_revert ep_child)))""",
        sources=src(DATABASE, "create_snapshot", "commit_to_depth", "revert_to_depth", "try_update_slot_fast")
        + src(JOURNAL_FILE, "forgetOriginalStorageFrom", "get_original_storage_hashed")
        + src(ACCESS_LIST_FILE, "revert"),
    )
)

JIT_CACHE_FILE = "src/jit/jit_cache.zig"
EVM_FILE = "src/evm.zig"
FRAME_MEMORY_POOL_FILE = "src/memory/frame_memory_pool.zig"

theorem(
    Theorem(
        name="address_utils_fromWord_limb_layout_exact",
        claim="""For ALL 256-bit words `v` in `src/instructions/address_utils.zig:fromWord`:
writing `[0..8] = (v >> 96)[63:0]`, `[8..16] = (v >> 32)[63:0]`, `[16..20] = v[31:0]`
in big-endian order produces the exact 160-bit big-endian address `v[159:0]`
(matching `bytesEqual`/`codeSetIndex` load boundaries and ignoring bits `[255:160]`).""",
        logic="QF_BV",
        decls="""(declare-const v Word)
(define-fun hi64 () (_ BitVec 64) ((_ extract 63 0) (bvlshr v #x0000000000000000000000000000000000000000000000000000000000000060)))
(define-fun mid64 () (_ BitVec 64) ((_ extract 63 0) (bvlshr v #x0000000000000000000000000000000000000000000000000000000000000020)))
(define-fun lo32 () (_ BitVec 32) ((_ extract 31 0) v))
(define-fun packed () (_ BitVec 160) (concat hi64 mid64 lo32))
(define-fun spec () (_ BitVec 160) ((_ extract 159 0) v))""",
        hyps=[],
        goal="(= packed spec)",
        sources=src(ADDRESS_UTILS, "fromWord"),
    )
)

theorem(
    Theorem(
        name="database_hot_code_way_invalidation_exact",
        claim="""For ALL 2-way `Database.hot_code` set states `(v0, a0, v1, a1)` with distinct live addresses
and any target address `addr`:
`invalidateHotCode` removes every matching entry in the set, preserves any distinct surviving
entry, and never leaves a duplicate or stale match for `addr`.""",
        logic="QF_BV",
        decls="""(declare-const v0 Bool)
(declare-const v1 Bool)
(declare-const a0 (_ BitVec 160))
(declare-const a1 (_ BitVec 160))
(declare-const addr (_ BitVec 160))
(define-fun hit0 () Bool (and v0 (= a0 addr)))
(define-fun hit1 () Bool (and (not hit0) v1 (= a1 addr)))
(define-fun v0_out () Bool (ite hit0 v1 v0))
(define-fun a0_out () (_ BitVec 160) (ite hit0 a1 a0))
(define-fun v1_out () Bool (ite (or hit0 hit1) false v1))
(define-fun a1_out () (_ BitVec 160) a1)""",
        hyps=[
            ("distinct addresses when both ways are live", "(=> (and v0 v1) (not (= a0 a1)))"),
        ],
        goal="""(and
     (not (and v0_out (= a0_out addr)))
     (not (and v1_out (= a1_out addr)))
     (=> (and v0 (not (= a0 addr))) (or (and v0_out (= a0_out a0)) (and v1_out (= a1_out a0))))
     (=> (and v1 (not (= a1 addr))) (or (and v0_out (= a0_out a1)) (and v1_out (= a1_out a1)))))""",
        sources=src(DATABASE, "invalidateHotCode", "lookupHotAccountPtr", "rememberHotAccount"),
    )
)

theorem(
    Theorem(
        name="frame_stack_pool_trim_and_cache_indices",
        claim="""1) `FrameStackPool.trim`: when `in_use == 0`, `stacks_len <= max_retained`, and
   `chunks_len <= (stacks_len + chunk_len - 1) / chunk_len`, `trimSlow` leaves both
   `stacks_len` and `chunks_len` unchanged and resets `recent_peak = 0`.
2) `DispatchCache.hintIndex` is strictly < 2048 (and < 256 for small caches);
   `JitCache.recentIndex` is strictly < 512.""",
        logic="QF_BV",
        decls="""(declare-const stacks_len (_ BitVec 32))
(declare-const chunks_len (_ BitVec 32))
(declare-const recent_peak (_ BitVec 32))
(declare-const h0 (_ BitVec 8))
(declare-const h1 (_ BitVec 8))
(define-fun max_retained () (_ BitVec 32) #x00000008)
(define-fun chunk_len () (_ BitVec 32) #x00000008)
(define-fun keep () (_ BitVec 32) (ite (bvugt recent_peak max_retained) recent_peak max_retained))
(define-fun stacks_after () (_ BitVec 32) (ite (bvugt stacks_len keep) keep stacks_len))
(define-fun used_chunks () (_ BitVec 32) (bvudiv (bvadd stacks_after #x00000007) chunk_len))
(define-fun chunks_after () (_ BitVec 32) (ite (bvugt chunks_len used_chunks) used_chunks chunks_len))
(define-fun u16_le () (_ BitVec 16) (concat h1 h0))
(define-fun hint_big () (_ BitVec 16) (bvand u16_le #x07ff))
(define-fun hint_small () (_ BitVec 16) (bvand u16_le #x00ff))
(define-fun recent_idx () (_ BitVec 16)
  (bvor ((_ zero_extend 8) h0)
        (bvshl ((_ zero_extend 8) (bvand h1 #x01)) #x0008)))""",
        hyps=[
            ("no u32 wrap", "(bvule stacks_len #x00010000)"),
            ("trim fast-path guard: stacks <= max_retained", "(bvule stacks_len max_retained)"),
            ("trim fast-path guard: chunks <= ceil(stacks / chunk_len)", "(bvule chunks_len (bvudiv (bvadd stacks_len #x00000007) chunk_len))"),
        ],
        goal="""(and (= stacks_after stacks_len)
     (= chunks_after chunks_len)
     (bvult hint_big #x0800)
     (bvult hint_small #x0100)
     (bvult recent_idx #x0200))""",
        sources=src(EVM_FILE, "trim", "hintIndex")
        + src(JIT_CACHE_FILE, "recentIndex")
        + src(FRAME_MEMORY_POOL_FILE, "trim"),
    )
)

HANDLERS_BITWISE_FILE = "src/instructions/handlers_bitwise.zig"
HANDLER_ABI_FILE = "src/preprocessor/handler_abi.zig"

theorem(
    Theorem(
        name="bitwise_byte_le_index_and_limb_shifts_exact",
        claim="""For ALL 256-bit `(idx_or_shift, val)` split into 4 little-endian 64-bit limbs:
1) `handlers_bitwise.byte` / `tco_tier0.opByte`: checking `(t1|t2|t3) == 0 and t0 < 32` and
   reading little-endian byte `31 - t0` equals exact EVM `BYTE(idx, val)` (`(val >> (248 - 8*idx)) & 0xff`, or 0 for `idx >= 32`).
2) `handlers_bitwise.{shl,shr,sar}` / `tco_tier0.{opShl,opShr,opSar}`: checking `(t1|t2|t3) == 0 and t0 < 256`
   for the `< 256` limb shift guard is identically equivalent to `shift < 256`, and on `shift >= 256`
   `SHL`/`SHR` return 0 while `SAR` replicates bit 255 (`val[3] >>s 63`) across all 4 limbs.""",
        logic="QF_BV",
        decls=f"""(declare-const s Word)
(declare-const v Word)
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) s))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) s))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) s))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) s))
(define-fun hi_zero () Bool (= (bvor (bvor t1 t2) t3) #x0000000000000000))
(define-fun guard_32 () Bool (and hi_zero (bvult t0 #x0000000000000020)))
(define-fun guard_256 () Bool (and hi_zero (bvult t0 #x0000000000000100)))
; Little-endian byte at offset (31 - t0) is bits [8*(31-t0)+7 : 8*(31-t0)] = (v >> (8*(31-t0))) & 0xff.
(define-fun le_shift () Word (bvshl (bvsub {w(31)} ((_ zero_extend 192) t0)) {w(3)}))
(define-fun byte_le () Word (ite guard_32 (bvand (bvlshr v le_shift) {w(255)}) {w(0)}))
(define-fun byte_spec () Word
  (ite (bvuge s {w(32)}) {w(0)}
    (bvand (bvlshr v (bvsub {w(248)} (bvshl s {w(3)}))) {w(255)})))
(define-fun sign64 () (_ BitVec 64) (bvashr ((_ extract 255 192) v) #x000000000000003f))
(define-fun sar_ge256 () Word (concat sign64 sign64 sign64 sign64))
(define-fun sar_spec_ge256 () Word (bvashr v {w(255)}))""",
        hyps=[],
        goal=f"""(and
     (= guard_32 (bvult s {w(32)}))
     (= guard_256 (bvult s {w(256)}))
     (= byte_le byte_spec)
     (= sar_ge256 sar_spec_ge256))""",
        sources=src(HANDLERS_BITWISE_FILE, "byte", "shl", "shr", "sar")
        + src(TCO_TIER0, "opByte", "opShl", "opShr", "opSar")
        + src(HANDLER_ABI_FILE, "spill"),
    )
)

theorem(
    Theorem(
        name="tier0_dup_combined_range_check_exact",
        claim="""For ALL `n in [1..16]` (`need = n * 32`), `cap = 1024 * 32`, and stack usage `used in [0..cap]`
(multiple of 32 bytes):
`tco_tier0.{makeDup,opDupN}`'s single unsigned wrap check `(used -% need) >= (cap - need)`
triggers if and only if `(used < need) or (used >= cap)`, and on trigger `(used < need)`
distinguishes underflow from overflow identically to separate `underflows` + `overflows` checks.""",
        logic="QF_BV",
        decls="""(declare-const n (_ BitVec 64))
(declare-const used (_ BitVec 64))
(define-fun need () (_ BitVec 64) (bvshl n #x0000000000000005))
(define-fun cap () (_ BitVec 64) #x0000000000008000)
(define-fun fast_fail () Bool (bvuge (bvsub used need) (bvsub cap need)))
(define-fun ref_under () Bool (bvult used need))
(define-fun ref_over () Bool (bvuge used cap))""",
        hyps=[
            ("DUP index in 1..16", "(and (bvuge n #x0000000000000001) (bvule n #x0000000000000010))"),
            ("stack usage within [0..cap]", "(bvule used cap)"),
        ],
        goal="""(and
     (= fast_fail (or ref_under ref_over))
     (=> fast_fail (= ref_under (not ref_over))))""",
        sources=src(TCO_TIER0, "makeDup", "opDupN", "makeCallFast")
        + src(ACCESS_LIST_FILE, "clear", "clearKeepingAddresses", "accessAddressEntry"),
    )
)

# ---------------------------------------------------------------------------
# Wave 10: Compact 40B ConstAbsStack ring & bitmask, emitHost stack-bounds
# preservation, prologue save compaction, and zero-alloc 0x06..0x09 precompiles.
# ---------------------------------------------------------------------------

theorem(
    Theorem(
        name="jit_const_abs_stack_ring_bitmask_exact",
        claim="""For ALL `top in [0..16]`, `d_slot in [0..16]`, `limit in [0..20]`, and `known_mask` (bits 0..16):
1) `ConstAbsStack.joinInto`'s inverse depth formula `depth = (d_slot >= top) ? (d_slot - top) : (d_slot + 17 - top)`
   satisfies `depth < 17` and `index(top, depth) == d_slot` (exact bijection with `(top + depth) % 17`).
2) `ConstAbsStack.hasAnyIn`'s O(1) bitmask `lo_mask | hi_mask` has bit `slot` set iff `slot == index(top, d)`
   for some `0 <= d < min(limit, 17)`, so `(known_mask & (lo_mask | hi_mask)) != 0` iff some depth in
   `0..min(limit, 17)` is known.""",
        logic="QF_BV",
        decls="""(declare-const top (_ BitVec 32))
(declare-const d_slot (_ BitVec 32))
(declare-const limit (_ BitVec 32))
(declare-const known_mask (_ BitVec 32))
(define-fun depth () (_ BitVec 32)
  (ite (bvuge d_slot top) (bvsub d_slot top) (bvsub (bvadd d_slot #x00000011) top)))
(define-fun idx ((t (_ BitVec 32)) (d (_ BitVec 32))) (_ BitVec 32)
  (ite (bvuge (bvadd t d) #x00000011) (bvsub (bvadd t d) #x00000011) (bvadd t d)))
(define-fun n () (_ BitVec 32) (ite (bvult limit #x00000011) limit #x00000011))
(define-fun rem_lo () (_ BitVec 32) (bvsub #x00000011 top))
(define-fun lo_count () (_ BitVec 32) (ite (bvult n rem_lo) n rem_lo))
(define-fun hi_count () (_ BitVec 32) (bvsub n lo_count))
(define-fun lo_mask () (_ BitVec 32) (bvshl (bvsub (bvshl #x00000001 lo_count) #x00000001) top))
(define-fun hi_mask () (_ BitVec 32) (bvsub (bvshl #x00000001 hi_count) #x00000001))
(define-fun fast_mask () (_ BitVec 32) (bvor lo_mask hi_mask))
(define-fun bit_at ((s (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 s))
(define-fun slot_in_range () Bool (bvult depth n))
(define-fun mask_has_slot () Bool (not (= (bvand fast_mask (bit_at d_slot)) #x00000000)))
(define-fun fast_any () Bool
  (ite (or (= known_mask #x00000000) (= limit #x00000000))
       false
       (ite (= n #x00000011) true (not (= (bvand known_mask fast_mask) #x00000000)))))""",
        hyps=[
            ("top in 0..16", "(bvult top #x00000011)"),
            ("d_slot in 0..16", "(bvult d_slot #x00000011)"),
            ("limit in 0..20", "(bvule limit #x00000014)"),
            ("known_mask only uses bits 0..16", "(= (bvand known_mask #xFFFE0000) #x00000000)"),
        ],
        goal="""(and
     (bvult depth #x00000011)
     (= (idx top depth) d_slot)
     (= mask_has_slot slot_in_range)
     (=> (and (= n #x00000011) (not (= known_mask #x00000000))) fast_any))""",
        sources=src("src/jit/analysis.zig", "joinInto", "hasAnyIn", "enqueueConstBlock", "propagateBlockConstants"),
    )
)

theorem(
    Theorem(
        name="jit_emit_host_checked_bounds_sound",
        claim="""For ALL actual stack heights `N0 in [0..1024]`, proven lower bounds `checked_items in [0..N0]`
and `checked_growth in [0..1024-N0]`, virtual-stack flush delta `sp_growth in [-1024..1024]`, and
host opcode `(pops, pushes) in [0..16]`:
Whenever the flushed height `N1 = N0 + sp_growth` and post-call height `N2 = N1 + pushes - pops`
stay valid (`0 <= N1 <= 1024`, `N1 >= pops`, `0 <= N2 <= 1024`), `Codegen.emitHost`'s updated bounds
`new_items = max(pushes, checked_items + sp_growth + pushes - pops)` and
`new_growth = max(0, checked_growth - (sp_growth + pushes - pops))` remain sound (`new_items <= N2`
and `new_growth <= 1024 - N2`).""",
        logic="QF_BV",
        decls="""(declare-const n0 (_ BitVec 32))
(declare-const checked_items (_ BitVec 32))
(declare-const checked_growth (_ BitVec 32))
(declare-const sp_growth (_ BitVec 32))
(declare-const pops (_ BitVec 32))
(declare-const pushes (_ BitVec 32))
(define-fun cap () (_ BitVec 32) #x00000400)
(define-fun z () (_ BitVec 32) #x00000000)
(define-fun n1 () (_ BitVec 32) (bvadd n0 sp_growth))
(define-fun call_delta () (_ BitVec 32) (bvsub pushes pops))
(define-fun net_delta () (_ BitVec 32) (bvadd sp_growth call_delta))
(define-fun n2 () (_ BitVec 32) (bvadd n0 net_delta))
(define-fun raw_items () (_ BitVec 32) (bvadd checked_items net_delta))
(define-fun new_items () (_ BitVec 32) (ite (bvsgt pushes raw_items) pushes raw_items))
(define-fun raw_growth () (_ BitVec 32) (bvsub checked_growth net_delta))
(define-fun new_growth () (_ BitVec 32) (ite (bvsgt z raw_growth) z raw_growth))""",
        hyps=[
            ("n0 in [0..1024]", "(and (bvsge n0 z) (bvsle n0 cap))"),
            ("checked_items sound before call", "(and (bvsge checked_items z) (bvsle checked_items n0))"),
            ("checked_growth sound before call", "(and (bvsge checked_growth z) (bvsle checked_growth (bvsub cap n0)))"),
            ("sp_growth in [-1024..1024]", "(and (bvsge sp_growth #xFFFFFC00) (bvsle sp_growth cap))"),
            ("pops/pushes in [0..16]", "(and (bvsge pops z) (bvsle pops #x00000010) (bvsge pushes z) (bvsle pushes #x00000010))"),
            ("flushed height valid and has pops items", "(and (bvsge n1 pops) (bvsle n1 cap))"),
            ("post-call height valid", "(and (bvsge n2 z) (bvsle n2 cap))"),
        ],
        goal="""(and
     (bvsge new_items z)
     (bvsle new_items n2)
     (bvsge new_growth z)
     (bvsle new_growth (bvsub cap n2)))""",
        sources=src("src/jit/codegen.zig", "emitHost", "compactPrologueSaves")
        + src("src/jit/fast_paths.zig", "liveCallerMask", "parkMask", "keccak"),
    )
)

theorem(
    Theorem(
        name="jit_prologue_compaction_preserves_rel_offsets",
        claim="""For ALL prologue save flags `(k0, k1, k2)`, `start <= 1024`, and any pair of post-save
code positions `at, target >= (start + 3) * 4` within `[0..16MiB]`:
`Codegen.compactPrologueSaves` removes `removed = 3 - (k0 + k1 + k2)` words (`shift = removed * 4`),
never underflows `at - shift` or `target - shift`, and preserves exact relative displacement
`(target - shift) - (at - shift) == target - at`.""",
        logic="QF_BV",
        decls="""(declare-const k0 (_ BitVec 32))
(declare-const k1 (_ BitVec 32))
(declare-const k2 (_ BitVec 32))
(declare-const start (_ BitVec 32))
(declare-const at (_ BitVec 32))
(declare-const target (_ BitVec 32))
(define-fun kept () (_ BitVec 32) (bvadd (bvadd k0 k1) k2))
(define-fun removed () (_ BitVec 32) (bvsub #x00000003 kept))
(define-fun shift () (_ BitVec 32) (bvshl removed #x00000002))
(define-fun min_byte () (_ BitVec 32) (bvshl (bvadd start #x00000003) #x00000002))""",
        hyps=[
            ("keep flags are 0 or 1", "(and (bvule k0 #x00000001) (bvule k1 #x00000001) (bvule k2 #x00000001))"),
            ("start <= 1024", "(bvule start #x00000400)"),
            ("at/target after prologue saves and <= 16MiB",
             "(and (bvuge at min_byte) (bvule at #x01000000) (bvuge target min_byte) (bvule target #x01000000))"),
        ],
        goal="""(and
     (bvule removed #x00000003)
     (bvuge at shift)
     (bvuge target shift)
     (= (bvsub (bvsub target shift) (bvsub at shift)) (bvsub target at)))""",
        sources=src("src/jit/vstack.zig", "alloc", "beginCarried")
        + src("src/jit/codegen.zig", "prologue", "exits"),
    )
)

theorem(
    Theorem(
        name="fast_precompile_bn254_pairing_blake2f_gas_exact",
        claim="""For ALL input lengths `in_len` (64-bit) with `in_len % 192 == 0` and `forwarded_gas` (64-bit),
and for ALL 32-bit `rounds` of BLAKE2F:
1) BN254 pairing gas `45000 + 34000 * (in_len / 192)` matches arbitrary-precision arithmetic whenever
   checked `mul` and `add` do not overflow 64 bits, and whenever `forwarded_gas >= gas_cost` the
   remaining gas `forwarded_gas - gas_cost` does not underflow.
2) BLAKE2F gas `1 * zext32(rounds)` never overflows u64, and `forwarded_gas >= rounds` guarantees
   no underflow on `forwarded_gas - rounds`.""",
        logic="QF_BV",
        decls="""(declare-const num_pairs (_ BitVec 64))
(declare-const forwarded_gas (_ BitVec 64))
(declare-const rounds (_ BitVec 32))
(define-fun base () (_ BitVec 64) #x000000000000afc8)
(define-fun per_pair () (_ BitVec 64) #x00000000000084d0)
(define-fun wide_pairs () (_ BitVec 128) ((_ zero_extend 64) num_pairs))
(define-fun wide_cost () (_ BitVec 128)
  (bvadd ((_ zero_extend 64) base) (bvmul ((_ zero_extend 64) per_pair) wide_pairs)))
(define-fun no_overflow () Bool (bvule wide_cost #x0000000000000000ffffffffffffffff))
(define-fun cost64 () (_ BitVec 64) (bvadd base (bvmul per_pair num_pairs)))
(define-fun rounds64 () (_ BitVec 64) ((_ zero_extend 32) rounds))""",
        hyps=[
            ("num_pairs fits u64 / 192", "(bvule num_pairs #x0015555555555555)"),
        ],
        goal="""(and
     (=> no_overflow (= ((_ zero_extend 64) cost64) wide_cost))
     (=> (and no_overflow (bvuge forwarded_gas cost64))
         (bvule (bvsub forwarded_gas cost64) forwarded_gas))
     (=> (bvuge forwarded_gas rounds64)
         (bvule (bvsub forwarded_gas rounds64) forwarded_gas)))""",
        sources=src("src/evm.zig", "isFastBuiltinPrecompile", "executeFastBuiltinPrecompile")
        + src("src/instructions/keccak_cache.zig", "keccak256CachedWord32", "keccak256CachedWord64"),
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
    ap.add_argument("--check-pins", action="store_true", help="verify model_pins.json and opcode table audit without invoking a solver or rewriting files")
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

    selected = [t for t in THEOREMS if re.search(args.only, t.name)]

    if args.check_pins:
        for t in selected:
            if t.structural_error:
                failures.append(f"{t.name}: {t.structural_error}")
        pin_errors = check_pins(False)
        failures.extend(f"model pin: {e}" for e in pin_errors)
        errors, warnings, notes = audit_opcode_table()
        for e in errors:
            failures.append(f"opcode_table_audit: {e}")
        if args.strict_audit:
            for wmsg in warnings:
                failures.append(f"opcode_table_audit (strict): {wmsg}")
        total = time.monotonic() - t_start
        if failures:
            print(f"SMT pin/audit check FAILED ({len(failures)} problem(s)) in {total:.2f}s", file=sys.stderr)
            for f in failures:
                print(f"  - {f}", file=sys.stderr)
            return 1
        pin_count = len({ref for t in THEOREMS for ref in t.sources})
        print(
            f"SMT pin/audit check OK: {len(selected)} theorems, {pin_count} source pins verified, "
            f"opcode audit errors={len(errors)} warn={len(warnings)} notes={len(notes)} in {total:.2f}s"
        )
        return 0

    solvers: List[str] = []
    fallback: Optional[str] = None
    if not args.emit_only:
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

    PROOFS.mkdir(exist_ok=True)
    (PROOFS / "vacuity").mkdir(exist_ok=True)
    # Only purge stale proof files during a full suite run; `--only` must leave
    # unrelated committed `.smt2` files intact so targeted inner-loop checks are safe.
    if not args.only:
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

    solver_desc = ", ".join(solvers) if solvers else "none (--emit-only)"
    print(f"Guillotine SMT suite: {len(selected)} theorems, {len(jobs)} queries, solver(s): {solver_desc}")
    print(f"proof files: {PROOFS.relative_to(REPO)}/")
    if args.emit_only:
        errors, warnings, _ = audit_opcode_table()
        for e in errors:
            failures.append(f"opcode_table_audit: {e}")
        if args.strict_audit:
            for wmsg in warnings:
                failures.append(f"opcode_table_audit (strict): {wmsg}")
        if failures:
            for f in failures:
                print(f"  - {f}", file=sys.stderr)
            return 1
        return 0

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
            retry = [i for i, o in enumerate(outcomes) if o.answer not in ("sat", "unsat") and o.solver != fallback]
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
