# In-process Rust EVM benchmarks

Each runner loads two [Guillotine bridges](guillotine_bridge.zig) and calls
all backends in the same process. For process startup and command-line
overhead, use the [CLI suite](../cli-suite/README.md).

| Runner | Guillotine modes | Peers | Expected `engine_count` |
|---|---|---|---:|
| [bench-uncached](crates/bench-uncached/src/main.rs) | ReleaseFast T0, unfused T1 and fused T1, plus ReleaseSafe fused T1 | evm2, revm, ethrex-levm | 7 |
| [bench-cached](crates/bench-cached/src/main.rs) | ReleaseFast and ReleaseSafe fused T1 with caching | evm2 and revm with the shared `keccak-cache-global` feature | 4 |
| [bench-jit](crates/bench-jit/src/main.rs) | ReleaseFast cold and warm T2, ReleaseSafe warm T2 | evm2 LLVM JIT cold and warm | 5 |

## Run one suite on Linux

Start at the repository root with Zig 0.17.1, the Rust nightly shown below
and `taskset`. Pick an idle CPU allowed by the host. For the JIT suite, also
install LLVM 23 (the runner targets 23.1.7) and set `LLVM_SYS_231_PREFIX`
to the directory containing `bin/llvm-config` and `lib/`.

Check [host admission](../cli-suite/README.md#compare-zig-and-revm-on-linux)
before building or measuring.

Build both shared libraries once. If loading fails, check that both library
paths point to this checkout's bridge builds.

```sh
zig build bench-rust-bridge -Doptimize=ReleaseFast -Dcpu=native -Dstrip=true
```

Select `bench-uncached`, `bench-cached` or `bench-jit` in the first line.
Each crate is a standalone Cargo workspace, so the command sets its output
directory explicitly. This example selects the [arithmetic fixture](fixtures/arithmetic.json).

```sh
suite=bench-cached
cpu=24
EVM2_DISPATCH_BACKEND=tco RUSTFLAGS="-C target-cpu=native" \
  cargo +nightly-2026-12-03 build --locked --release \
  --manifest-path "bench/rust-suite/crates/$suite/Cargo.toml" \
  --target-dir "target/$suite" &&
taskset -c "$cpu" "target/$suite/release/$suite" \
  --fixtures bench/rust-suite/fixtures \
  --lib-fast zig-out/lib/libguillotine_rust_suite_fast.so \
  --lib-safe zig-out/lib/libguillotine_rust_suite_safe.so \
  --out "results-$suite.json" --filter arithmetic
```

## Verify the comparison

[Suite core](crates/suite-core/src/lib.rs) loads the JSON files under
`--fixtures`, excluding `manifest.json`. `--filter` matches a case-sensitive
substring of each workload name. For example, `arithmetic` also selects
`modulararithmetic` and `signedarithmetic`. Omit the filter for all 23 checked-in
workloads.

Check the exit status before reading the report. Preflight requires successful
execution and compares success, gas used and output digest across backends.
Warmups and measured samples must agree with their backend's preflight.
A failure can leave an older report at the same path.

Check `fixture_count`, `engine_count` and `parity_all_passed` in the new JSON
report. An unmatched filter can produce a successful report with zero fixtures.
For the example above, expect three fixtures and four backends.
