#!/usr/bin/env bash
# Regenerates tools/gpu-evm/workloads/bytecode. Run it from the repository root.
#
#   build.sh           writes the files
#   build.sh --check   fails when the checked-in files differ from a fresh build
#
# Needs solc 0.8.30 and cast (Foundry) for keccak256. The output is checked in, so building and
# running the benchmarks needs neither. Files in bytecode/mainnet are runtime code of deployed
# mainnet contracts that the repository already holds for its CPU benchmarks.
set -euo pipefail
here=tools/gpu-evm/workloads
[ -d "$here/contracts" ] || { echo "run build.sh from the repository root" >&2; exit 2; }
solc --version | grep -q 'Version: 0.8.30+commit.73712a01' || { echo "solc 0.8.30 is required" >&2; exit 2; }
command -v cast > /dev/null || { echo "cast is required" >&2; exit 2; }

flags=(--optimize --optimize-runs 200 --evm-version cancun --no-cbor-metadata)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here"/contracts/* "$tmp/"
mkdir -p "$tmp/out" "$tmp/bytecode/mainnet"

compile() { (cd "$tmp" && solc "${flags[@]}" --bin --bin-runtime --overwrite -o out "$1" > /dev/null); }
runtime() { cp "$tmp/out/$1.bin-runtime" "$tmp/bytecode/$1.hex"; }
creation() { cp "$tmp/out/$1.bin" "$tmp/bytecode/$1.init.hex"; }

# The router computes pool addresses from the hash of the pool's creation code.
compile Pair.sol
hash=$(cast keccak "0x$(cat "$tmp/out/Pair.bin")")
cat > "$tmp/PairCodeHash.sol" <<SOL
// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// keccak256 of the creation code of Pair.sol. Written by build.sh.
bytes32 constant PAIR_CODE_HASH = $hash;
SOL

for name in Token PairFactory Router Staking OrderBook Airdrop Disperse Hasher MathLab Sorter Factory Abyss; do
  compile "$name.sol"
  runtime "$name"
done
runtime Pair
creation Token
creation Vault
runtime Vault
(cd "$tmp" && solc --strict-assembly --evm-version cancun --bin Trap.yul) 2> /dev/null |
  grep -E '^[0-9a-f]{20,}$' | tr -d '\n' > "$tmp/bytecode/Trap.hex"

python3 - "$tmp/bytecode/mainnet" <<'PY'
import json, sys

def code(workload, length):
    data = json.load(open(f"bench/compare/workloads/{workload}.json"))
    found = {a["code"][2:].lower() for a in data["accounts"] if len(a["code"]) == 2 * length + 2}
    if len(found) != 1:
        sys.exit(f"{workload}: no unique contract of {length} bytes")
    return found.pop()

for name, workload, length in [
    ("WETH9", "weth", 3124),
    ("TetherToken", "usdt", 11075),
    ("FiatTokenProxy", "usdc_proxy", 2186),
    ("FiatToken", "fiat_token", 23464),
    ("UniswapV2Pair", "uniswap_v2_pair", 11293),
    ("UniswapV2Router02", "univ2_router", 21943),
    ("UniswapV3Pool", "uniswap_v3_pool", 22142),
]:
    open(f"{sys.argv[1]}/{name}.hex", "w").write(code(workload, length))
PY

{
  echo "# name  bytes  keccak256. Written by build.sh."
  echo "# solc 0.8.30+commit.73712a01 ${flags[*]}"
  for file in "$tmp"/bytecode/*.hex "$tmp"/bytecode/mainnet/*.hex; do
    name=${file#"$tmp/bytecode/"}
    echo "${name%.hex}  $(($(wc -c < "$file") / 2))  $(cast keccak "0x$(cat "$file")")"
  done
} > "$tmp/bytecode/HASHES"

if [ "${1:-}" = --check ]; then
  grep -q "pair_code_hash: u256 = $hash;" "$here/code.zig" || { echo "code.zig: pair_code_hash is stale" >&2; exit 1; }
  diff -r "$tmp/bytecode" "$here/bytecode"
  diff "$tmp/PairCodeHash.sol" "$here/contracts/PairCodeHash.sol"
  echo "bytecode is up to date"
  exit 0
fi
mkdir -p "$here/bytecode/mainnet"
cp "$tmp"/bytecode/*.hex "$tmp/bytecode/HASHES" "$here/bytecode/"
cp "$tmp"/bytecode/mainnet/*.hex "$here/bytecode/mainnet/"
cp "$tmp/PairCodeHash.sol" "$here/contracts/PairCodeHash.sol"
sed -i '' "s/pair_code_hash: u256 = 0x[0-9a-f]*;/pair_code_hash: u256 = $hash;/" "$here/code.zig"
cat "$here/bytecode/HASHES"
