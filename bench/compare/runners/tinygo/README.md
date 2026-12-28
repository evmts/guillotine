# TinyGo native EVM experiment

This runner measures two ways to execute Osaka bytecode on a native CPU. The interpreter decodes PUSH immediates and indexes valid JUMPDESTs once. The ahead-of-time (AOT) compiler generates Go basic blocks from the same bytecode. Calldata and gas arrive at runtime. Standard Go builds the same sources as a compiler control.

The AOT compiler batches stack checks and fixed gas charges per basic block, resolves immediate jumps, and tracks stack operands as local values. It can specialize stack heights, small constant divisors, and fixed memory ranges. Dynamic jumps use the decoded destination set. Memory growth and variable gas charges still execute at runtime.

## Measurements

One logical CPU (6) on an AMD EPYC 7443P running Linux x86-64. TinyGo 0.45.0, LLVM 22.1.4, Go 1.26.0. Median of three round medians in nanoseconds per warm call, 101 samples per round, 20 warmups requested, reversed engine order in the second round. The Zig binary reported native JIT frames for all eight JIT measurements.

| Workload | Zig dispatch | Zig JIT | TinyGo interpreter | TinyGo AOT | Go interpreter | Go AOT |
|---|---:|---:|---:|---:|---:|---:|
| Arithmetic loop | 46,982 | 46,672 | 337,990 | 66,400 | 410,116 | 93,904 |
| Memory loop | 29,071 | 17,331 | 306,960 | 51,800 | 463,908 | 71,163 |
| Transient storage | 33,871 | 50,902 | 250,150 | 19,480 | 355,134 | 64,313 |
| Unique Keccak | 507,830 | 506,139 | 1,543,160 | 1,351,440 | 1,605,993 | 1,199,687 |
| Fibonacci | 10,980 | 2,100 | 106,250 | 4,520 | 163,047 | 15,561 |
| Factorial | 11,351 | 2,300 | 114,830 | 12,100 | 163,327 | 26,831 |
| bswap64 | 830 | 690 | 1,760 | 670 | 2,561 | 1,110 |
| bswap64_opt | 820 | 670 | 1,580 | 450 | 2,290 | 980 |

Compiling the eight contracts into one executable took 0.25 s for Go source generation, 12.02 s for the TinyGo build (3,757,640 bytes), and 0.37 s for the standard Go build (2,711,409 bytes). These wall times include tool startup and use populated dependency caches. The SHA-256 of the prebuilt Zig comparison binary was `519aac02a6153027a6c4fee3f75833fe30fd1aa3ec7332575ffff945086bfc67`.

Six held-out Solidity contracts from the Rust-suite fixtures ran with the same engine, CPU affinity, three rounds, and 31 samples per round. A seventh candidate, recursive factorial, calls itself through the EVM host and exceeds single-frame coverage.

| Solidity workload | Zig dispatch | Zig JIT | TinyGo interpreter | TinyGo AOT | Go interpreter | Go AOT |
|---|---:|---:|---:|---:|---:|---:|
| Bitwise | 65,713 | 23,890 | 540,260 | 52,970 | 891,345 | 149,836 |
| Modular arithmetic | 5,460 | 4,431 | 44,090 | 10,160 | 67,743 | 15,701 |
| Shifts | 8,300 | 2,940 | 82,380 | 10,720 | 122,845 | 37,111 |
| Signed arithmetic | 54,102 | 42,881 | 339,490 | 52,791 | 539,251 | 124,115 |
| Fibonacci | 7,650 | 4,260 | 65,440 | 4,689 | 104,454 | 16,450 |
| Memory | 37,692 | 14,361 | 302,120 | 77,290 | 483,709 | 149,166 |

TinyGo AOT ran 1.14–23.51× faster than its interpreter across all 14 contracts. Keccak had the smallest improvement. The compiler removes dispatch around each hash, but still executes the full Keccak permutation. TinyGo uses the portable Go crypto implementation because the native TinyGo linker cannot consume Go assembler. The standard Go build uses its normal architecture-specific crypto path.

TinyGo and standard Go time frame reset and execution only. Their timers exclude fixture parsing, contract compilation, bytecode lookup, intrinsic gas calculation and output validation. Zig times its complete warm EVM simulation, including transaction bookkeeping. This distinction matters particularly for sub-microsecond calls. The figures measure selected contracts on one host and do not establish block throughput.

## Reproduce

From the Guillotine repository root, use Go 1.26 and TinyGo 0.45.0 on PATH.

```sh
go -C bench/compare/runners/tinygo test ./...
python3 -m unittest discover -s bench/compare/runners/tinygo
zig build bench-compare-build
python3 bench/compare/runners/tinygo/compare.py --samples 101 --rounds 3
python3 bench/compare/runners/tinygo/compare.py --samples 31 --rounds 3 \
  bench/rust-suite/fixtures/{bitwise,modulararithmetic,shifts,signedarithmetic,fibonacci,memory}.json
```

On Linux, prefix the Python command with `taskset -c 6` to pin all six engines to CPU 6. Use `--zig PATH` or `--tinygo PATH` to select an existing binary. Pass workload names or fixture JSON paths after the options. Each reported row requires equal success, total gas used, and every return byte across all six engines. Separate alternate-input checks compare frame gas, halt reason, and output between the TinyGo interpreter and AOT.

Alternate inputs whose calldata floor exceeds the fixture's gas limit are skipped. If both modes reject an alternate input at the same unsupported instruction, the check passes. The runner accepts `-` in place of calldata hex and then reads the hex from stdin.

## Execution coverage

The experiment handles zero-value, single-frame calls with an empty access list and gas up to 2²⁴. Implemented operations cover 256-bit arithmetic and comparisons, stack manipulation, calldata and code access, jumps, memory expansion and copying, Keccak, transient storage, and return/revert. Each invocation clears transient storage and starts with zero-length memory. The runner applies Osaka transaction intrinsic gas and the calldata floor when reporting totals.

Persistent accounts and storage, account or block context beyond the implemented opcodes, nested calls, creation, logs, and precompiles are outside the experiment. Executing an unsupported instruction rejects the sample. The fixtures and unit tests cover only part of Osaka execution semantics.
