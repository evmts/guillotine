#!/usr/bin/env bash
set -euo pipefail

# MANUAL-ONLY Full Ethereum Mainnet Chain Replay in revm (Genesis -> Tip).
# NEVER invoke this from CI, cron, or automated benchmark sweeps.

if [ "${CONFIRM_FULL_CHAIN_REPLAY:-}" != "1" ]; then
  echo "ABORT: Full-chain revm replay is strictly manual-only (extremely expensive)." >&2
  echo "To run intentionally:" >&2
  echo "  CONFIRM_FULL_CHAIN_REPLAY=1 ./bench/full-chain-revm/run-manual.sh --blocks-jsonl /path/to/mainnet-blocks.jsonl" >&2
  exit 3
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUSTFLAGS="-C target-cpu=native" cargo build --release --manifest-path "$ROOT/Cargo.toml"
exec "$ROOT/target/release/full-chain-revm-replay" --i-know-full-chain-is-expensive "$@"
