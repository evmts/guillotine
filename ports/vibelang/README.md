# Experimental VibeLang port

The production runner remains Zig. This directory contains an independent AOT execution prototype, its compiler extension and a separate parity harness. The current reference is Guillotine b3ceefa75f953820689e2cd2aa8bbbe917d2c387.

| Component | How to run and inspect it |
| --- | --- |
| Interpreter, frame transactions, state and blocks | [EVM tests and benchmark procedure](evm/README.md) |
| Native backend for the EVM | [Pinned compiler, build and limitations](compiler/README.md) |
| Coverage inventory and test tooling | [Parity harness using a clean maintenance compiler](parity/README.md) |
| DA footprint and FastLZ | [Mutation and differential evidence](parity/evidence/README.md) |

## Readiness

Both EVM builds passed 825 checks apiece and matched the reference results across 122 files. The Z3 script checks three bounded model queries. The native compiler is experimental and retains allocations. Its sanitizer checks ran with leak detection disabled. Use short-lived isolated processes with public fixtures only.

The 1,000-transaction diagnostic on a shared M3 Max took 33.88 ms with native AOT and 9.58 ms with Zig. See [the raw measurements](evm/oracle/m3-max-diagnostic.json). This microbenchmark cannot establish execute-block non-regression or performance on a mainnet replay.

The EVM module inventory still counts 522 untouched files in src and lib. The separate parity examples do not change the EVM inventory. The port lacks production integrations, the complete proof callback, raw type 6 decoding and full fixture coverage. Keep the Zig entry points in place until the missing modules, parity gates, resource handling and performance are resolved.
