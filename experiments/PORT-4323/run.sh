#!/usr/bin/env bash
# Full evidence run. Needs cargo; Zig 0.17.1 adds the two Guillotine checks.
# Usage: bash experiments/PORT-4323/run.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
cd "$root"

if command -v zig >/dev/null; then
  out=${FEE_OUT:-$root/zig-out/lib}
  mkdir -p "$out"
  zig build-lib -dynamic -OReleaseFast -lc -femit-bin="$out/libgfee.so" \
    --dep layer2 -Mroot="$here/guillotine/fee_bridge.zig" \
    --dep voltaire -Mlayer2=src/layer2/mod.zig \
    -Mvoltaire=lib/voltaire/src/root.zig
  zig build bench-chain-base-bridge -Dcpu=native
  export GUILLOTINE_FEE_LIB=$out/libgfee.so
  export GUILLOTINE_BENCH_LIB=$root/zig-out/lib/libguillotine_base_bench.so
else
  echo "zig not found: both Guillotine checks will be SKIPPED" >&2
fi

# Same dependency pins as the comparator; cargo only renames the root package.
cp bench/chains/base/compare/Cargo.lock "$here/Cargo.lock"
manifest=$here/Cargo.toml
cargo test --release --manifest-path "$manifest" -- --nocapture
for command in "verify 2000" history bench; do
  echo "## $command"
  # shellcheck disable=SC2086
  cargo run -q --release --manifest-path "$manifest" -- $command
done
