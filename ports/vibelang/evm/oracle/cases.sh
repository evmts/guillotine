#!/bin/bash
# Generate the deterministic differential corpus into a fresh directory.
# Run from Guillotine's root with bash ports/vibelang/evm/oracle/cases.sh OUT.
set -euo pipefail
oracle=$(cd "$(dirname "$0")" && pwd)
workloads=$oracle/../../../../bench/compare/workloads
out=${1:?supply a new case directory}
mkdir "$out"
mkdir "$out/random"
node "$oracle/workload.mjs" "$workloads" "$out/message"
node "$oracle/workload.mjs" "$workloads" "$out/txn" txn
node "$oracle/block.mjs" "$out/message" "$out/blocks"
node "$oracle/directed.mjs" "$workloads" "$out/edges"
node "$oracle/arith.mjs" 8128 2000 "$out/random/arith.case"
node "$oracle/chain.mjs" "$out/random/chain.case"
node "$oracle/fuzz.mjs" 8141 1500 "$out/random/message.case"
node "$oracle/fuzz.mjs" 8250 1500 "$out/random/tx.case" chain
node "$oracle/rlp.mjs" 8432 3000 "$out/random/rlp.case"
node "$oracle/recode.mjs" 8487 3000 "$out/random/recode"
node "$oracle/proof.mjs" 1918 150 "$out/random/proof"
node "$oracle/frames.mjs" 8141 512 "$out/random/frames.case"
node "$oracle/fusions.mjs" 1969 4000 "$out/random/fusions.case"
