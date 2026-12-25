#!/bin/sh
# Runs the whole experiment and prints its tables.
#
#   LLVM_SYS_231_PREFIX=/path/to/llvm-23 sh experiments/PORT-4351/run.sh OUT_DIR
#
# Needs Zig 0.17.1 ($ZIG, default zig), Rust 1.100 or newer and LLVM 23.1 with
# llvm-config. Close other programs: every number below is a wall-clock time.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
mkdir -p "$1"
out=$(cd "$1" && pwd)
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$out/target}" RUSTFLAGS="-C target-cpu=native"

python3 -I "$here/bridge/build.py" "$out/bridges"
cargo test --release --manifest-path "$here/core/Cargo.toml"
cargo build --release --manifest-path "$here/core/Cargo.toml"
# The harness starts from bench-jit's lock file, so both use the same evm2.
[ -f "$here/harness/Cargo.lock" ] || cp "$repo/bench/rust-suite/crates/bench-jit/Cargo.lock" "$here/harness/Cargo.lock"
cargo build --release --manifest-path "$here/harness/Cargo.toml"
cargo build --release --locked --manifest-path "$repo/bench/rust-suite/crates/bench-jit/Cargo.toml"

bin=$CARGO_TARGET_DIR/release
bridge=$out/bridges/lib/libjit_frontier.so
fixtures=$out/fixtures
mkdir -p "$fixtures"
while read -r name; do
    ln -sf "$repo/bench/compare/workloads/$name.json" "$fixtures/$name.json"
done < "$here/workloads.txt"

# The corrected bridge, see bridge/build.py. It stands in for the ReleaseSafe one
# too: no rule below reads that row.
suite=$out/bridges/lib/libguillotine_rust_suite_fixed.so
"$bin/bench-jit" --fixtures "$fixtures" --out "$out/today.json" --lib-fast "$suite" --lib-safe "$suite"
"$bin/jit-frontier" endpoints --bridge "$bridge" --fixtures "$fixtures" --out "$out/endpoints.json"
"$bin/jit-frontier" measure --bridge "$bridge" --fixtures "$fixtures" --calls 1000 --seed 1 --out "$out/train.json"
"$bin/jit-frontier" measure --bridge "$bridge" --fixtures "$fixtures" --calls 1000 --seed 2 --out "$out/held-out.json"

"$bin/frontier" report "$out/train.json"
"$bin/frontier" score "$out/train.json" "$out/held-out.json" "$out/today.json" "$out/endpoints.json"
for trace in payments payments-long one-shots hot-contract; do
    "$bin/frontier" plan "$out/train.json" "$here/traces/$trace.json" "$out/$trace.plan.json"
    "$bin/jit-frontier" replay --bridge "$bridge" --fixtures "$fixtures" --plan "$out/$trace.plan.json" --out "$out/$trace.replay.json"
    "$bin/frontier" verify "$out/$trace.plan.json" "$out/$trace.replay.json"
done

# Is a predicted break-even real? Run contracts below and above it.
mkdir -p "$out/probes"
"$bin/frontier" probe "$out/train.json" "$out/probes" | while read -r p; do
    "$bin/jit-frontier" replay --bridge "$bridge" --fixtures "$fixtures" --plan "$out/probes/$p.plan.json" --out "$out/probes/$p.replay.json"
done
"$bin/frontier" judge "$out/train.json" "$out/endpoints.json" "$out/probes"
