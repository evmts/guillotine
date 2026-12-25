#!/usr/bin/env bash
# Builds the existing ethrex runner for comparison. On the base commit it does not compile
# (E0593: replay.rs calls `prepare` with three arguments, the runner's takes one), so this builds a
# copy that differs only in that call. Run from the repository root.
set -euo pipefail
copy=${OUT:-experiments/PORT-4315/out}/baseline/runners
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-experiments/PORT-4315/target}
mkdir -p "$copy/ethrex/src" "$copy/evm2/src"
cp bench/blocks/runners/ethrex/Cargo.toml bench/blocks/runners/ethrex/Cargo.lock "$copy/ethrex/"
cp bench/blocks/runners/evm2/src/replay.rs "$copy/evm2/src/"
sed 's/replay::run("ethrex", prepare)/replay::run("ethrex", |bundle, _, _| prepare(bundle))/' \
  bench/blocks/runners/ethrex/src/main.rs > "$copy/ethrex/src/main.rs"
diff bench/blocks/runners/ethrex/src/main.rs "$copy/ethrex/src/main.rs" || true
cargo build --release --locked -j "${JOBS:-2}" --manifest-path "$copy/ethrex/Cargo.toml"
