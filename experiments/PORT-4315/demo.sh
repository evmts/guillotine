#!/usr/bin/env bash
# Builds the prototype and both demo ledgers, then runs the demo. Run from the repository root.
# OUT and CARGO_TARGET_DIR can point elsewhere.
set -euo pipefail
here=experiments/PORT-4315
out=${OUT:-$here/out}
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$here/target}
mkdir -p "$out"
# Pin every dependency to the versions the existing runners use.
[ -e $here/Cargo.lock ] || cp bench/blocks/runners/ethrex/Cargo.lock $here/Cargo.lock
[ -e $here/oracle/Cargo.lock ] || cp bench/blocks/runners/revm/Cargo.lock $here/oracle/Cargo.lock
cargo build --release -j "${JOBS:-2}" --manifest-path $here/Cargo.toml
cargo build --release -j "${JOBS:-2}" --manifest-path $here/oracle/Cargo.toml
tool=$CARGO_TARGET_DIR/release/ethrex-ledger
oracle=$CARGO_TARGET_DIR/release/revm-ledger

mismatch() { # The command must report a mismatch (exit 1), not fail to run (exit 2).
  local status=0
  "$@" || status=$?
  [ "$status" = 1 ] || { echo "expected a mismatch, got exit $status" >&2; exit 1; }
}

"$tool" generate mixed 100 100 1 "$out/mixed.json"
"$tool" record "$out/mixed.json" "$out/ethrex.json"
echo "--- a ledger written by revm, checked by ethrex"
"$oracle" "$out/mixed.json" "$out/revm.json"
"$tool" verify "$out/mixed.json" "$out/revm.json"
echo "--- an engine with three silent state bugs: receipts are exact, state is wrong"
"$tool" generate hot 100 100 2 "$out/hot.json"
"$tool" record "$out/hot.json" "$out/faulty.json" --fault 3:10 --fault 40:7 --fault 90:50
mismatch "$tool" serial "$out/hot.json" "$out/faulty.json"
mismatch "$tool" verify "$out/hot.json" "$out/faulty.json"
echo "--- one transaction from the end of the window, alone"
"$tool" tx "$out/mixed.json" "$out/ethrex.json" 98 42
