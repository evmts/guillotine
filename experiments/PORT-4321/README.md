# Arc payment lane (PORT-4321)

An experiment beside `bench/chains/arc/compare`. It asks what an Arc payments developer
could do if USDC calls did not run through an EVM interpreter or JIT at all.

`trace.rs` executes a call over the genesis `FiatTokenProxy` and `NativeFiatTokenV2_2`
bytecode and keeps the expression behind every word. What remains is a short program plus
guards, split by how often each part has to run: once per epoch, per account or per
transaction. `lane.rs` runs those programs over dense state and hashes mapping slots in SIMD
batches. Any transaction without a matching path runs in the maintained `ArcHandler`, which
`build.rs` compiles in from `compare/src/main.rs` unmodified. A new path is admitted only if
it predicts the interpreter's receipt byte for byte.

Run from the repository root:

```sh
export RUSTFLAGS="-C target-cpu=native"
cp bench/chains/arc/compare/Cargo.lock experiments/PORT-4321/Cargo.lock   # same dependency versions
cargo build --release --manifest-path experiments/PORT-4321/Cargo.toml
cargo test --release --manifest-path experiments/PORT-4321/Cargo.toml
L=experiments/PORT-4321/target/release/arc-lane
$L compile                    # residual program sizes
$L verify 1000 2000           # lockstep fuzz against ArcHandler, seeds 0..1000
$L controls                   # three deliberately broken lanes must be caught
$L bench 200000 3             # equal streams through every engine
$L sample 1000000 > payouts.csv
$L preflight payouts.csv 1000000000        # add `revm` for the interpreter's answer
```

## Limits

- `transfer`, `transferFrom`, `approve` and `balanceOf` compile. Other calls are interpreted.
- Only top-level calls compile, at the comparator's fixed fees (40 gwei cap, 5 gwei tip).
- State is in memory. Signature recovery, trie roots and block gas limits are not modeled,
  in either engine.
- The oracle is the comparator's port of arc-node, so gaps listed in that file apply here.
- Mapping-slot aliasing assumes distinct preimages have distinct Keccak-256 hashes.
