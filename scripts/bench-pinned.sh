#!/usr/bin/env bash
# Entry point for the pinned benchmark runner. All logic lives in scripts/bench-pinned.py.
#
#   scripts/bench-pinned.sh run --out /tmp/r.json -- ./zig-out/bin/guillotine-bench-blocks --bundle B --jit
#   scripts/bench-pinned.sh ab --base BASE_BIN --cand CAND_BIN --out-dir /tmp/ab -- --bundle B --jit
#   scripts/bench-pinned.sh --self-test
#
# Rejects runs with cpu/wall < 0.99 or an SMT sibling over 10% busy, re-pins every 0.2 s against the
# cpu-slices.sh cron, and fails hard unless parity is exact (298,346/298,346 on the canonical bundle).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"

if [ "${1:-}" = "--self-test" ]; then
  exec python3 "$here/test_bench_pinned.py"
fi

if [ "$(uname -s)" != "Linux" ]; then
  echo "bench-pinned: this host cannot pin a benchmark. Run it on nyc-01 or nyc-02:" >&2
  echo "  scripts/factory-host-guard.sh offload --kind bench -- bash scripts/bench-pinned.sh $*" >&2
  exit 4
fi

exec python3 "$here/bench-pinned.py" "$@"
