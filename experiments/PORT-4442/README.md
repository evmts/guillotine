# KZG on any JVM: the c-kzg-4844 Java binding without a native library

Experiment PORT-4442. Nothing outside this directory changes.

**Decision: EXPERIMENT.** Keep the JNI binding as the fast path. Try the bytecode engine here as the
fallback for hosts where the native library cannot load, and for short-lived processes.

## Whose problem this is

`lib/voltaire/lib/c-kzg-4844/bindings/java` is a vendored copy of `ethereum/c-kzg-4844`: every file is
identical to upstream tag v2.1.1, except that upstream's `src/test` is missing. Guillotine never
builds, tests or ships it; its own build uses the Zig binding. Fixes to the binding therefore belong
upstream. The user is a JVM developer who depends on `io.consensys.protocols:jc-kzg-4844`.

That developer gets a jar with five native libraries. It fails at startup on every other host, on
hosts that forbid native access or have no writable temporary directory, and it needs about two
seconds to load the trusted setup where it does run.

## What is compared

| | how |
|---|---|
| Today | the vendored JNI binding (`NativeKzg`) |
| Best improvement on the current stack | the same library behind a pool of platform threads and a read-write lock (`ManagedNativeKzg`), plus libraries for more hosts (`natives.sh`) |
| Different approach | unmodified c-kzg and blst, compiled to WebAssembly by clang and then, ahead of time, to JVM bytecode. The trusted setup is loaded at build time and shipped as a memory image (`BytecodeKzg`) |
| Both | native first, bytecode as the fallback, refusing a trusted setup that the fallback does not hold (`AnyKzg`) |

There is no cryptographic code here. All of it comes from c-kzg and blst at build time.

## Results

One x86_64 virtual machine, 4 cores, shared with other jobs, Java 21 unless noted.

**Same answers.** All 325 consensus vectors pass (108 of them must be rejected) with the bytecode
engine on Java 11, 17, 21 and 25, and with the JNI binding on Java 21. 123 results on random inputs
are identical in both, 53 of them rejections.

**Where it starts.** One process that verifies one consensus vector:

| host | vendored JNI | published 2.1.3 jar | bytecode | native first |
|---|---|---|---|---|
| Java 11 | yes | no, needs Java 17 | yes | yes, native |
| Java 17, 21, 25 | yes | yes | yes | yes, native |
| Java 25 with `--illegal-native-access=deny` | no | no | yes | yes, bytecode |
| unwritable temporary directory | no | no | yes | yes, bytecode |
| CPU without a library (simulated) | no | no | yes | yes, bytecode |

**How soon.** Median of 18 processes each, in turns, load average 1.2 to 2.6:

| ms | JNI | bytecode |
|---|---|---|
| process start to exit, one blob verified | 2274 (2004-2580) | 602 (504-644) |
| of which opening the library | 2046 | 86 |
| of which the first verification | 5 | 255 |

**How fast, once warm.** Median ms of 11 calls each, in turns, one thread, precompute 8, load average
1.7 to 2.6:

| | JNI | bytecode | ratio |
|---|---|---|---|
| verifyProof | 1.50 | 14.8 | 9.9 |
| verifyBlobProof | 2.77 | 20.7 | 7.5 |
| verifyBlobProofBatch, 6 blobs | 8.96 | 59.4 | 6.6 |
| verifyCellProofBatch, 128 cells | 20.3 | 152 | 7.5 |
| computeCells | 3.64 | 12.4 | 3.4 |
| blobToCommitment | 47.3 | 328 | 6.9 |
| computeBlobProof | 53.4 | 449 | 8.4 |
| computeCellsAndProofs | 223 | 2091 | 9.4 |
| recoverCellsAndProofs, half the cells | 270 | 2451 | 9.1 |

An earlier run that did not take turns had `verifyBlobProof` at 1.97 against 19.9 ms, a ratio of 10.
Chicory 1.7.5, an existing WebAssembly runtime for the JVM, runs the same module with
`verifyBlobProof` at 31.0 ms and `blobToCommitment` at 733 ms.

**On a server with virtual threads.** Eight handlers on 4 carriers compute cell proofs for 10 s; an
unrelated handler sleeps 2 ms at a time. How late it wakes up, and what the machine gets done:

| | median | worst | blobs/s |
|---|---|---|---|
| JNI | did not run at all in 10 s | | 13.0 |
| JNI behind a pool | 0.1 ms | 8.5 ms | 15.9 |
| bytecode | 1.6 ms | 7.9 ms | 1.2 |

An earlier run of the JNI case let it wake up 19 times in 8 s, 320 ms late at the median. The first
version of the bytecode engine used `Thread.yield()` and starved the handler for seconds in 6 of 9
such runs; the present one did so in 0 of 7, with a longest wait of 0.65 s on a busy machine.

**Interrupting a proof computation.** Median of 9:

| | caller blocked | CPU time spent afterwards |
|---|---|---|
| JNI | 315 ms | 315 ms |
| JNI behind a pool | 0.2 ms | 324 ms |
| bytecode | 0.1 ms | 0.1 ms |

**Reloading the trusted setup while other threads verify.** The JNI binding ends the JVM with SIGSEGV.
The pool with its lock and the bytecode engine survive.

**Copying is not the problem.** Calling the native library through the FFM API with off-heap buffers
saves nothing measurable: `computeCells` 3.15 ms with JNI and 3.18 ms without copies,
`verifyBlobProof` 2.04 and 2.02 ms (n = 600, in turns).

**More native libraries.** `natives.sh` cross-compiles the unmodified binding for six Linux targets.
The x86_64 glibc library passes all 325 vectors; the other five were compiled but never run.

**Can the tests fail?** Eight signedness bugs were planted in the translator, one at a time. The
operator test notices all eight. The consensus vectors notice seven; they miss a wrong unsigned
64-bit comparison (opcode 0x54). Tampered blobs, proofs, images and setups are refused.

## What this does not show

- The hosts without a binary were simulated by setting `os.arch`, and the unwritable temporary
  directory by pointing at `/proc`. Nothing ran on Alpine, arm64, riscv64 or Windows.
- `verifyBlobProof` was at most 10 times slower on this machine. Other CPUs may differ.
- The bytecode engine is too slow for a node that computes cell proofs.
- The fast start comes from the memory image, not from bytecode. A native binding could ship an image
  as well, but only with changes to c-kzg's C code.
- blst is constant-time by design in its own builds. Nothing here checks whether that survives
  WebAssembly and a JIT compiler. Verification and blob commitments use public data; do not use this
  engine for secrets.
- `natives.sh` covers missing CPUs at native speed. Where a maintainer is willing to build and test
  those libraries, that is the better answer for them. It does not help with a denied native access,
  a missing temporary directory or startup time.

## Threshold

Ship the fallback if, on Java 11, 17, 21 and 25 and on at least one real host without a published
binary (Alpine on arm64, or riscv64), all of this holds:

1. all 325 consensus vectors pass;
2. median `verifyBlobProof` is at most 15 times that of a native build on the same host;
3. the median time from process start to the first verified blob is at most 1 s.

Drop it if any of these fails, or if the published jar gains libraries for those hosts, works with
`--illegal-native-access=deny` and starts within 1 s. Replacing JNI altogether would need
`computeCellsAndProofs` within 2 times native.

## Try it

Needs clang and wasm-ld (LLVM 18), and a JDK 11 or later. Run from the repository root:

```sh
K=lib/voltaire/lib/c-kzg-4844
X=experiments/PORT-4442
sh $X/build.sh $K /tmp/kzg
java -cp /tmp/kzg/kzg-jvm.jar kzg.jvm.Demo
```

The vendored copy lacks the consensus vectors. They are in `tests/` of the upstream v2.1.5 source:

```sh
sh $X/test.sh /tmp/kzg <c-kzg-4844 v2.1.5>/tests
```

With `BINDING` (class path of the compiled JNI binding with its library) and `SETUP`
(`$K/src/trusted_setup.txt`) set, `test.sh` also compares both engines, and `bench.sh` repeats the
measurements. `hosts.sh` prints the table of hosts.
