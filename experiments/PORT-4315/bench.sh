#!/usr/bin/env bash
# Times the existing runner and the prototype on the same bundles. Run demo.sh and baseline.sh first,
# from the repository root, on an otherwise idle machine.
set -euo pipefail
out=${OUT:-experiments/PORT-4315/out}
bin=${CARGO_TARGET_DIR:-experiments/PORT-4315/target}/release
rounds=${ROUNDS:-5}
uptime
for spec in "mixed 100 100 1" "hot 100 100 2" "tiny 100 200 3"; do
  read -r shape blocks txs seed <<< "$spec"
  "$bin/ethrex-ledger" generate "$shape" "$blocks" "$txs" "$seed" "$out/$shape.json"
  "$bin/ethrex-ledger" record "$out/$shape.json" "$out/$shape.ledger.json"
  "$bin/blocks-ethrex" --bundle "$out/$shape.json" --iterations "$rounds" --warmup 1 --json "$out/$shape.runner.json"
  "$bin/ethrex-ledger" bench "$out/$shape.json" "$out/$shape.ledger.json" "$rounds" "$out/$shape.bench.json"
done
uptime
