# Historical opcode regressions

The old patches sometimes disagree about operand order. These tests use pop
order, with the first argument on top. They exercise the current EVM against
literal results and a separate integer oracle. Some patches originally changed
a reference interpreter that has since moved or been removed. The table maps
behavior across revisions, without assuming that every part of a commit is
covered or that the old executable was reproduced.

## Run

From the repository root, build the current shared library. On macOS use the
same commands with the library suffix changed to .dylib.

```sh
zig build shared -Doptimize=ReleaseFast
export GUILLOTINE_FFI_LIB="$PWD/zig-out/lib/libguillotine_ffi.so"
python3 -B -m unittest discover -s scripts/opcodes -v
python3 -B scripts/opcodes/prove_words.py
```

The Linux SDK job runs the tests on its fresh build. The formal verification
job runs the proof with the same pinned Z3 binary as the SMT suite. Local runs
need the Python standard library and the Z3 executable on PATH.

## Arithmetic, comparison and bitwise operations

| Regression | Historical commits |
|---|---|
| SUB, DIV, SDIV, MOD and SMOD positions and zero divisors | 23ffa1d9, 116da330, 98dc836f, 16613a0b, 4468ca58, 4be05995, b4655e0b, 5d277c53, 30ff0d5b, 0894518a, d6931ad8, 392ea709 |
| Arithmetic and comparison operand conventions | 3bdb3f54, a4457a13, d8956d55, 6b515085 |
| LT, GT and signed comparisons | 09b05ce2, af1cd1db, 9aedabb7, 3f1960ce, 9c5a303a, 03392dd7 |
| Third operand modulus and wide intermediate | 327d1a8b, 23c6a313, 3573b74c, ea1788c5, dcf73041 |
| EXP base, exponent and byte-count pricing in Cancun | 2219059b, 6c5d3eff, f5b70c85, 606681db, dfcc4d0d |
| Shift direction, sign fill, large counts and extension index | 66ac775c, 0e343c2a, 62a03a74, 77d6543c |

Each fixed vector in test_words.py calls the C SDK with a single opcode and
a store/return epilogue. It compares success, gas and exact bytes. The CLI
runs one transaction per generated batch, packs each result into its own
memory word, and checks the digest of the complete return data, exact gas
including memory expansion, and status. The corpus uses 192 cases per opcode
with seed 0xB4655E0B plus the opcode number. The timing check runs a separate
96-case workload for seven iterations after warmup. It checks repeatability
and reports execution time. Gas is deterministic. Compare timings only on
equivalent machines.

The Z3 check in prove_words.py reads selected straight-line argument and
operator expressions from handlers_arithmetic.zig, handlers_comparison.zig
and handler_abi.zig. For arbitrary 256-bit stack inputs it checks SUB and the
four inequalities, and checks operand positions at the DIV, MOD, SDIV, SMOD,
ADDMOD, MULMOD, EXP and SIGNEXTEND helper boundaries. The swapped SUB control
must have a counterexample. Separate models check the carry and borrow rule in
verified_ops.addmodReduced and addmod64Reduced on reduced inputs, and the
SHL/SHR/SAR overshift branches in handlers_bitwise.zig assuming correct u8
limb shifts. The extraction assumes a valid stack, normal dispatch and the
existing handler shapes. It does not prove the compiler, the full handlers,
the helper bodies, gas accounting, or any removed reference interpreter.
The existing Lean Arithmetic module separately checks signed arithmetic,
SIGNEXTEND, SAR, BYTE and EXP byte counting.
