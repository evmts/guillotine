#!/usr/bin/env bash
# Run Guillotine inside alloy-rs/evm2's own Criterion benchmark suite (evmts/evm2 fork).
#
# Usage:
#   ./bench/run-evm2-criterion.sh [--parity-only] [--filter <regex>]
#
# Environment overrides:
#   EVM2_DIR              Path to evmts/evm2 checkout (default: .cache/evmts-evm2)
#   EVM2_REPO             Git URL to clone if EVM2_DIR does not exist (default: https://github.com/evmts/evm2.git)
#   EVM2_RUST_TOOLCHAIN   Cargo toolchain for nightly TCO (default: +nightly)
#   EVM2_PIN_CORE         Optional CPU core for taskset pinning (e.g. 28)
#   EVM2_BENCH_REVM       Include revm v43 (default: 1)
#   EVM2_BENCH_GUILLOTINE_COLD Include 100% cold zero-pre-analysis Guillotine (default: 1)
#   EVM2_BENCH_GUILLOTINE_JIT  Include Guillotine x86_64 JIT (requires LLVM_SYS_231_PREFIX + --features jit,guillotine)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EVM2_DIR="${EVM2_DIR:-$ROOT/.cache/evmts-evm2}"
EVM2_REPO="${EVM2_REPO:-https://github.com/evmts/evm2.git}"
TOOLCHAIN="${EVM2_RUST_TOOLCHAIN:-+nightly}"
PARITY_ONLY=0
FILTER=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --parity-only) PARITY_ONLY=1; shift ;;
    --filter) FILTER="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

echo "==> Building Guillotine Criterion C-ABI bridge (ReleaseFast, native CPU)"
(cd "$ROOT" && zig build bench-evm2-bridge -Dcpu=native)

if [[ ! -d "$EVM2_DIR/.git" && ! -d "$EVM2_DIR/.jj" ]]; then
  echo "==> Cloning $EVM2_REPO into $EVM2_DIR"
  mkdir -p "$(dirname "$EVM2_DIR")"
  git clone --depth 1 "$EVM2_REPO" "$EVM2_DIR"
fi

FEATURES="guillotine"
if [[ -n "${LLVM_SYS_231_PREFIX:-}" ]]; then
  FEATURES="jit,guillotine"
fi

PREFIX=()
if [[ -n "${EVM2_PIN_CORE:-}" ]] && command -v taskset >/dev/null 2>&1; then
  PREFIX=(taskset -c "$EVM2_PIN_CORE")
fi

export GUILLOTINE_LIB_DIR="$ROOT/zig-out/lib"
export EVM2_DISPATCH_BACKEND="${EVM2_DISPATCH_BACKEND:-tco}"
export RUSTFLAGS="${RUSTFLAGS:--C target-cpu=native}"
export EVM2_BENCH_REVM="${EVM2_BENCH_REVM:-1}"
export EVM2_BENCH_GUILLOTINE=1
export EVM2_BENCH_GUILLOTINE_COLD="${EVM2_BENCH_GUILLOTINE_COLD:-1}"

cd "$EVM2_DIR"
if [[ "$PARITY_ONLY" -eq 1 ]]; then
  echo "==> Running zero-tolerance differential parity check across evm2 suite"
  cargo $TOOLCHAIN bench -p evm2-cli --features "$FEATURES" --bench evm -- --test ${FILTER:+"$FILTER"}
else
  echo "==> Running evm2 Criterion benchmarks (features=$FEATURES, backend=$EVM2_DISPATCH_BACKEND)"
  "${PREFIX[@]}" cargo $TOOLCHAIN bench -p evm2-cli --features "$FEATURES" --bench evm -- ${FILTER:+"$FILTER"}
fi
