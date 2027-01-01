#!/usr/bin/env bash
# Builds both lanes at the dependency versions that the repository already locks for its own runners.
# Usage: bash experiments/PORT-4346/build.sh OUT_DIR
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
runners="$here/../../bench/compare/runners"
out="${1:?usage: build.sh OUT_DIR}"
mkdir -p "$out"
export RUSTFLAGS="${RUSTFLAGS:--C target-cpu=native}"
for engine in evm2 revm; do
  crate="$here/lanes/$engine"
  # Seed from the runner's lockfile: Cargo keeps every version it already pins and only renames the
  # root package, so no dependency is upgraded behind the benchmark's back.
  if [ ! -f "$crate/Cargo.lock" ]; then
    sed "s/^name = \"compare-$engine\"\$/name = \"lane-$engine\"/" "$runners/rust-$engine/Cargo.lock" > "$crate/Cargo.lock"
  fi
  cargo build --release -j "${JOBS:-2}" --manifest-path "$crate/Cargo.toml" --target-dir "$out/target-$engine"
  cp "$out/target-$engine/release/lane-$engine" "$out/lane-$engine"
done
