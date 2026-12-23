# Compiled Blood proofs

`verify_ir.py` checks the LLVM IR that Blood compiles into the release library against EVM specifications, using Z3.

| Internal function | Property | Inputs |
| --- | --- | --- |
| `guillotine.memory_gas_cost(words)` | returns `min(3 * words + words * words / 512, 2^64 - 1)` | `0..2^37 - 1` |
| `guillotine.word_count(bytes)` | returns `ceil(bytes / 32)` | every `u64` |

For each input the proof also shows that the function returns, never traps, and has no undefined behavior or poison
in the normalized IR. The gas range covers the 524288-word memory limit and the point where the cost saturates.
Inputs from `2^37` up are not covered.

A proof exists only where a run reported `PROVED`. This file does not record results; the `--report` JSON does.

## Run

From the repository root, with Python 3.10+, Blood, clang, LLVM `opt` and `z3`:

```sh
python3 -m unittest blood/verify/test_verify_ir.py
python3 blood/verify/verify_ir.py /tmp/guillotine.ll --build blood --mutants --report /tmp/guillotine-verify.json
```

The exit code is 0 only if every function is proved and, with `--mutants`, every mutant is refuted.

| Mode | Input | Target |
| --- | --- | --- |
| `--build blood` | builds, captures and normalizes the IR | internal functions |
| `--production` | IR that is already normalized | internal functions |
| neither | IR that defines `blood_memory_gas_cost` and `blood_word_count` as plain integer code | those exports, gas up to 524288 |

The last mode is for unit fixtures. On real Blood output it reaches the unmodelled C wrapper and fails.

`--opt` defaults to `/opt/homebrew/opt/llvm@22/bin/opt` if it exists, otherwise `opt` on `PATH`. `--cc` defaults to
`/usr/bin/clang`.

## How the proof is bound to the code

```text
fresh copy of package.blood + src/
   | blood build guillotine --release --emit cdylib
   v
captured .ll --clang--> libguillotine_blood + guillotine_blood.h
   | llvm-link -S, only if the proof targets are in several modules
   v
raw.ll
   | opt -S -passes=mem2reg,instcombine,simplifycfg
   v
normalized .ll --verify_ir.py--> SMT --z3--> unsat = proved
```

- Blood's `--emit ir` only accepts programs with an entry point, so `--build` points `BLOOD_CC` at a wrapper. The wrapper
  copies each `.ll` argument, then runs the real compiler on the same arguments. The object cache is off, because a
  cache hit skips clang.
- Blood may split the library into several modules. Both functions, and every other proof target in this directory that
  the build defines, must have exactly one linked definition among them. Symbols must match
  `blood$guillotine_guillotine.<name>$<32 hex digits>` and be `internal fastcc` or `hidden fastcc`.
- If those definitions are in one module, that module is the raw IR. If they are in several, the `llvm-link` next to
  `--opt` joins only those modules, in order of their SHA-256. Their `target` lines must be equal. Afterwards every
  target must still have its symbol and linkage, with no copy left, or the build fails.
- Other modules may hold `available_externally fastcc` copies of a hidden definition, which clang can inline but never
  links. Each copy must have the same symbol, return type, parameters, attributes and body text, and the attribute
  groups, metadata, types and globals it names must match too. Functions that the body calls are not compared. Two
  differences are allowed:
  - The function's `align`, which only places the code.
  - A copy whose header lacks exactly `willreturn mustprogress`, when the linked definition has it. Blood emits
    `word_is_zero` this way. The copy is the same code with fewer promises, so clang may assume less about it, not more.
    The reverse, a copy with promises that the linked definition lacks, is refused.
- The build fails on any other linkage (such as `weak`), an alias, a second linked definition, or a copy without a
  linked definition. A target outside the table above may be absent; its own verifier then fails.
- The tool translates that body and every function it calls. There is no handwritten model.
- Build files go in a new `<ir>.build-*` directory next to the requested IR file. The tool never deletes it.
- The report has SHA-256 hashes of the sources, selected modules (`raw_inputs`), raw IR, normalized IR, library, header
  and verifier, plus the commands and tool versions. `link` has the path, hash, version and command of `llvm-link`, or
  `null` if it did not run. `prove.py` checks these and pins the hashes and version, without paths. The normalized IR hash changes between runs because `opt` writes the input path into the file.

## How the gas proof avoids multiplication

Z3 times out on the 128-bit product `words * words`. The proof replaces that product with `square`, an arbitrary 128-bit
value, in both the code and the specification.

```text
fixed inputs, exact square ----sat----> refuted
        | unsat
        v
every input, any square ------unsat---> proved, method "any square"
        | sat: replay that input with the exact square ----sat----> refuted
        v unsat
every input, exact square ----unsat---> proved, method "concrete"
        | sat -> refuted
```

- **Sound:** every real run is the case `square = words * words`, so a proof for all values of `square` covers it.
- **Exact:** only products of `arg` and its zero extensions are replaced. Two unsigned 64-bit factors fit in 128 bits, so
  the low 64 bits are an extract, and the 256-bit product in the `nuw` check is a zero extension.
- **Counterexamples are real:** a failure in the abstract model alone never refutes the code. The exact model decides.
- Mutants meet the fixed inputs first, which include the saturation boundary. One that passes them gets the full check.

A function with no such product skips the abstract step. The report records the `method` for each function.

## Why a pass means something

- Code without a model (unknown calls, traps, other memory access) must be proved unreachable.
- Memory is limited to stack slots of an integer or `{ i64, i64 }`, at constant offsets. Bounds, alignment and
  uninitialized bytes are checked. A pointer that reaches a call fails the proof.
- Loops, recursion and undefined names are rejected. The scalar verifier rejects `noreturn` but trusts the compiler for other function attributes after the parameter list.
- A solver timeout, error or `unknown` is a failure.
- After each proof, the exact model must refute a specification that is off by one.
- `--mutants` changes one instruction at a time in the normalized IR and requires a counterexample for each. A mutant
  that still passes is printed and fails the run.

## Trust boundary

Not proved:

- **C exports.** `blood_memory_gas_cost` and `blood_word_count` enter the Blood runtime, set up trap recovery and call
  the internal functions. None of that is modelled.
- **Everything else in the library**, including `blood_u256_op` and `blood_evm_exec_raw`.

Assumed:

- `verify_ir.py` models LLVM semantics correctly, and Z3 is sound.
- The normalization passes are correct, and the raw IR has no undefined behavior on the covered inputs. `opt` may
  replace undefined behavior with a defined result, so a proof of its output does not rule that out in its input.
- clang's own optimizer, code generation, the linker and the CPU are correct. clang compiles each captured module on its
  own, not the linked or normalized IR.
- `llvm-link` joins modules without changing what a function computes. The checks after linking cover the symbols and
  linkage of the proof targets, not their bodies or the functions they call.
- `saturating_add` and `checked_add` come from Blood's standard library as `available_externally` bodies. The proof uses
  those bodies and assumes the definitions linked into the library are equivalent. The report lists them under
  `external_bodies`.
- Callers pass defined values.

## U256

[WORDS.md](WORDS.md) covers the proofs of the 256-bit word functions and what they leave out.

## Lean

No Lean theorem covers Blood code today. The existing Zean proofs start from Zig AIR and do not carry over.

A Lean pipeline needs a translator from this IR subset to Lean definitions, LLVM semantics for that subset, and theorems
relating the result to `GuillotineSpec`. Generated definitions must carry the IR hash and be regenerated in CI. Lean is
the better fit for the loop invariants and multiplication lemmas above; Z3 stays useful for the straight-line parts.
