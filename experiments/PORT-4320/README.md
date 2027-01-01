# PORT-4320: bill an Arbitrum transaction exactly, at simulation speed

Experiment for `bench/chains/arbitrum/compare`. Nothing in production uses it.

Arbitrum charges for L1 data by compressing each transaction with Brotli and billing only
the compressed length. `Sizer` computes that length exactly without compressing: no output,
no command buffer, no allocation. See `src/lib.rs`.

- `tests/oracle.rs`: equality with the C encoder Nitro pins, and with the units billed in
  four captures from real Nitro nodes. Level 0 is the negative control.
- `quote`: price a raw transaction, or benchmark pricing alone.
- `compare`: the comparator's seven workloads on its own revm revision and ArbOS peer, with
  only the poster-pricing step swapped.

From the repository root (the lockfile copy pins every crate to the original's versions):

```sh
cp bench/chains/arbitrum/compare/Cargo.lock experiments/PORT-4320/
cd experiments/PORT-4320
CASES=600000 cargo test --release
cargo run --release --bin quote -- bench
cargo run --release --features evm --bin compare

# Optional: also check transactions, gas and balances against Guillotine itself.
(cd ../.. && zig build bench-chain-arbitrum-bridge -Dcpu=native)
GUILLOTINE_BENCH_LIB=../../zig-out/lib/libguillotine_arbitrum_bench.so \
  cargo run --release --features evm --bin compare
```

Known weak spot: on 100 KB of random bytes the sizer takes about twice as long as the C
encoder with pooled memory, because it counts every literal of blocks that end up stored raw.

Limits: level 1 only (ArbOS 20 and later), inputs up to 4 MiB, timed only
on x86-64. The match rules must change if Nitro changes its Brotli revision or level.
