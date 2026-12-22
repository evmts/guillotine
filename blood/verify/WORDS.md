# Compiled 256-bit word proofs

`verify_words.py` checks the LLVM IR of Blood's word functions against 256-bit bit-vector semantics, using Z3.

| Function | Specification, for every 256-bit `a` and `b` |
| --- | --- |
| `word_add`, `word_sub` | `a + b`, `a - b` modulo 2^256 |
| `word_and`, `word_or`, `word_xor`, `word_not` | the bitwise operation |
| `word_lt` | unsigned `a < b` |
| `word_is_zero`, `word_is_negative` | `a == 0`, bit 255 of `a` |

A pass also shows that every result bit is written and is not poison, and that every load and store stays in bounds.

Only a passing report establishes these properties for a specific build.

## Build, prove and pin

`prove.py` builds the library once and runs both verifiers on that build. From the repository root, with Python 3.10+,
Blood, clang, LLVM `opt` and `z3`:

```sh
python3 -m unittest blood/verify/test_prove.py
mkdir -p blood/out
python3 blood/verify/prove.py --out blood/out/proved
```

```text
blood/ --verify_ir.py --build--> raw.ll + library
                                   |-- mem2reg,instcombine,simplifycfg --> guillotine.ll --> 2 functions + mutants
                                   '-- sroa,instcombine,simplifycfg -----> words.ll ------> 9 functions + mutants
```

`--out` must not exist, so an earlier result cannot be reused. A pass writes these files last:

| File | Contents |
| --- | --- |
| `libguillotine_blood.dylib` or `.so` | the library from this build, for `--blood-lib` in `blood/fuzz` and `blood/bench` |
| `ir_pins.json` | SHA-256 of the sources, raw IR, both normalized IRs, library, verifiers and tools; tool versions; each function's symbol and mutant counts |

Use the library only if the command exits 0 and `ir_pins.json` exists. The run fails if:

- a command fails, or a report is missing, malformed or not a pass
- the functions are not exactly the expected 2 + 9
- a function has no refuted mutant, or a mutant survives
- a build output does not match its reported hash
- the sources, verifiers or tools change during the run

The directory also keeps the IR, the full reports and the build directory. Those contain local paths; `ir_pins.json` does
not. The hash of `guillotine.ll` changes with the output path, because `opt` writes its input path into the file. The tool
hashes cover only the named executables, not the libraries or toolchains they load.

## Run the word verifier alone

With `z3` on `PATH` and IR normalized as described under [Input](#input):

```sh
python3 -m unittest blood/verify/test_verify_words.py
python3 blood/verify/verify_words.py word.ll --mutants --report /tmp/guillotine-words.json
```

The exit code is 0 only if every function passes. The report records the IR's SHA-256, the Z3 version, the full symbol
names and any counterexample. It is written on failure too, with `"passed": false`.

## Input

Normalize the compiler's module first, so that locals become registers:

```sh
opt -S -passes=sroa,instcombine,simplifycfg <captured-module>.ll -o word.ll
```

## Model

```text
%arg_0 --> a: 32 bytes, read only     offset 0   8   16  24
%arg_1 --> b: 32 bytes, read only     limb   l0  l1  l2  l3   (l0 is least significant)
%__sret -> out: 32 bytes, starts uninitialized
```

- The tool finds the body by symbol, `blood$guillotine_guillotine.<name>$<hash>`. Zero or two matches is a failure.
- Each function must be one block. A pointer is a region plus a constant offset. Loads and stores are whole `i64` limbs.
- Unknown instructions, attributes, metadata, calls, branches and pointers are rejected, as are stores to an input and
  reads of unwritten output.
- `verify_ir.py` supplies the scalar instruction semantics, including poison from overflow flags, and the solver runner.
  A bug there affects both tools. Rerun these tests after changing it.

## Negative tests

- After each proof, the same encoding must refute a specification with its lowest bit flipped.
- `--mutants` changes the IR you pass in, one line at a time: operations, comparisons, carry intrinsics and limb offsets.
  Every mutant must be refuted by a counterexample or rejected. A survivor fails the run. So does a solver timeout.
- The unit tests cover wrong bodies, swapped operands, dropped carries, poison, bad memory access and bad signatures.

## Assumptions

- Callers pass 8-byte-aligned, dereferenceable 32-byte buffers whose limbs are defined, and the output does not overlap
  an input. The IR states the pointer rules as parameter attributes, and the tool requires them. It does not check callers.
- `opt` preserves meaning, and so do the later LLVM passes, code generation and the linker.
- The IR came from the Blood sources you ship. `verify_words.py` alone hashes only the IR. `prove.py` ties the IR and the
  library to source hashes.
- The instruction model matches LLVM, and Z3 is sound.

## Not covered

- `read_word`, `write_word`, `eval_op` and the exported `blood_u256_op`. Big-endian conversion, slice lengths, opcode
  dispatch and operand order at the ABI therefore remain unproved.
- `word_slt` and `word_negate`, which use stack slots and calls. Supporting them needs `alloca` regions and call inlining.
- Shifts, multiplication, division, modulo and exponentiation.
