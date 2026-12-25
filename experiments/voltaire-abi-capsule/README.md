# Native ABI capsule: offline packaging pilot

Goal: a clean integrator can select a pinned target archive, install it without
the producer toolchain or network, then use the same in-process ABI. Ship no new
implementation and make missing target coverage explicit. This is a scratch
distribution experiment, not a Voltaire installer or production change.

From the repository root, on x86_64 Linux with Python 3.9+, GNU cc, and GNU ar:

```sh
python3 -B experiments/voltaire-abi-capsule/run.py
```

The runner builds an original, non-cryptographic C fixture. Both the default
System V convention and GCC's Microsoft x64 calling-convention attribute are
exercised across separately compiled caller/callee files. Both are Linux ELF;
the latter is **not** an MSVC build, Windows COFF, or a Windows runtime test.
There is no RISC-V executable. Each trial uses a fresh output path and the
same ABI consumer and input cases across all three methods:

- **rebuild**: compile and archive the backend before linking the consumer.
- **warm-cache**: reuse the same raw archive from a populated local cache.
- **capsule**: unpack a producer-supplied archive with exact target, ABI label,
  revision and byte-digest checks before linking the consumer.

Measure staging and total wall-clock time separately. Trial order rotates.
This is a warm OS page cache, not a fresh VM, and excludes producer build and
distribution. The offline install check strips compiler tools from PATH; the
consumer still needs its normal app compiler/linker. No benchmark is a
measurement of Guillotine or Voltaire's real dependency graph.

Minimal CLI (use archives from a suitable trusted producer):

```sh
python3 -B capsule.py pack backend.a backend.cap --target x86_64-linux-gnu --abi sysv --revision demo
python3 -B capsule.py install backend.cap selected.a --target x86_64-linux-gnu --abi sysv --revision demo
```

Both commands refuse to overwrite an output. An absent/mismatched target has
no source fallback. A digest identifies bytes; it does not establish origin.
The target/ABI labels are producer declarations, not object-format detection or
a proof of link closure. Before using real artifacts, pin the dependency
closure, toolchain/runtime baseline, license notices and provenance, then link
the same real consumer and run upstream correctness fixtures on each target.
