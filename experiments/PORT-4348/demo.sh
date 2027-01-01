#!/usr/bin/env bash
# Same contract, same call: today's compile-everything start, tiered full, and coverage slicing.
# Needs LLVM 22 (LLVM_SYS_221_PREFIX), like the original runner. Run from anywhere.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
compare="$here/../../bench/compare"
: "${LLVM_SYS_221_PREFIX:?set it to an LLVM 22 prefix}"
export PATH="$LLVM_SYS_221_PREFIX/bin:$PATH"
# Reuse the original runner's lockfile, so every dependency version is identical.
[ -e "$here/Cargo.lock" ] ||
  sed 's/^name = "compare-revmc"$/name = "port-4348"/' "$compare/runners/rust-revmc/Cargo.lock" > "$here/Cargo.lock"
RUSTFLAGS="${RUSTFLAGS:--C target-cpu=native}" cargo build --release --locked --manifest-path "$here/Cargo.toml"
bin="${CARGO_TARGET_DIR:-$here/target}/release/port-4348"
for arm in eager full sliced; do
  "$bin" --workload "$compare/workloads/${1:-seaport}.json" --arm "$arm" --ms 60000 --settle-ms 300 --txs 20000000 |
    python3 -I -c 'import json,sys
r=json.load(sys.stdin)
if r["status"]!="ok": sys.exit(str(r))
n=r["native_after_ns"]
print("%-7s first result %9.2f ms   native after %9.2f ms   compiled %6d of %6d bytes   %s, %d checked" % (r["arm"], r["first_tx_done_ns"]/1e6, (n or 0)/1e6, sum(c["kept"] for c in r["compiles"]), sum(c["bytes"] for c in r["compiles"]), r["status"], r["checked"]))'
done
