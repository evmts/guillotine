#!/usr/bin/env bash
# Build evmscope and show it on the repository's workloads. Run from anywhere.
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-$(mktemp -d)}
CGO_ENABLED=0 go build -mod=readonly -o "$out/evmscope" .
echo "== 1. Two engines the benchmark accepts as identical, with the block values its runners use"
"$out/evmscope" verify -env runner fixtures/blockhash_to_storage.json || true
echo "== 2. The same transaction with aligned block values"
"$out/evmscope" verify fixtures/blockhash_to_storage.json
echo "== 3. A trace from another program, with one gas value changed, checked against geth"
w=../../bench/compare/workloads/uniswap_v3_pool.json
"$out/evmscope" trace -engine gevm "$w" | sed '3000s/"gas":"0x/"gas":"0x1/' | "$out/evmscope" check -trace - "$w" || true
echo "== 4. A real DeFi call, every step and the post-state"
"$out/evmscope" verify "$w"
