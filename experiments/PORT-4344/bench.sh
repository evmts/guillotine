#!/usr/bin/env bash
# Time and peak memory to find out whether, and where, geth and gevm differ:
#   lockstep  evmscope verify: every step, logs, post-state, and the untraced loops
#   pipes     both EIP-3155 traces compared as streams by cmp, no files: steps and output only
#   gate      the two go-evms binaries at their smallest sample count: gas and output only
# Usage: bench.sh <evmscope> <dir with compare-geth and compare-gevm> <workload dir> [name...]
set -euo pipefail
scope=$1 bin=$2 dir=$3
shift 3
names=("$@")
[ ${#names[@]} -gt 0 ] || names=(usdt aggregation_router_v6 erc20_transfer burntpix snailtracer)
now() { date +%s%N; }
ms() { echo $((($(now) - $1) / 1000000)); }
median() { printf '%s\n' "$@" | sort -n | sed -n "$((($# + 1) / 2))p"; }
printf '%-24s %12s %14s %14s %10s %16s\n' workload steps 'lockstep ms' 'pipes ms' 'gate ms' 'traces, bytes'
for n in "${names[@]}"; do
  w=$dir/$n.json l=() p=() g=()
  for _ in 1 2 3; do
    t=$(now); out=$("$scope" verify -json "$w"); l+=("$(ms "$t")")
    t=$(now); cmp <("$scope" trace -engine geth "$w") <("$scope" trace -engine gevm "$w"); p+=("$(ms "$t")")
    t=$(now)
    for e in geth gevm; do
      "$bin/compare-$e" -workload "$w" -engine $e -warmup 0 -min-samples 1 -max-samples 1 >/dev/null
    done
    g+=("$(ms "$t")")
  done
  bytes=$("$scope" trace -engine geth "$w" | wc -c)
  steps=$(sed 's/.*"steps":\([0-9]*\).*/\1/' <<<"$out")
  printf '%-24s %12s %14s %14s %10s %16s\n' "$n" "$steps" "$(median "${l[@]}")" "$(median "${p[@]}")" "$(median "${g[@]}")" $((2 * bytes))
done
