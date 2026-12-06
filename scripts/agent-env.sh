#!/usr/bin/env bash
# Zero-friction Agent environment bootstrap & doctor for Guillotine (Zig 0.17.1).
#
# Solves the #1 recurring agent pain point: finding the exact pinned Zig 0.17.1,
# Cargo/Rust, LLVM-MCA/objdump, Lean/Elan, Z3/Bitwuzla, and Smithers (`smthrs`)
# across macOS (M3 Max), Linux bare-metal (`nyc-01`/`nyc-02`), and CI sandboxes.
#
# Usage:
#   source scripts/agent-env.sh                 # export PATH into current shell
#   scripts/agent-env.sh --doctor               # print JSON/human tool & PMU readiness
#   scripts/agent-env.sh -- <cmd> [args...]     # exec command with resolved toolchain

set -euo pipefail

PINNED_ZIG="0.17.1"

_prepend_if_dir() {
  local dir="$1"
  if [ -d "$dir" ]; then
    case ":${PATH:-}:" in
      *":$dir:"*) ;;
      *) export PATH="$dir:${PATH:-}" ;;
    esac
  fi
}

# Resolve exact pinned Zig 0.17.1 first so agents never accidentally pick 0.15.2
for zcand in \
  "$HOME/.zvm/$PINNED_ZIG" \
  "$HOME/zig-$PINNED_ZIG" \
  "$HOME/.local/zig-$PINNED_ZIG" \
  "$HOME/.local/share/mise/installs/zig/$PINNED_ZIG/bin" \
  "$HOME/.local/bin"; do
  if [ -x "$zcand/zig" ]; then
    ver="$("$zcand/zig" version 2>/dev/null || true)"
    if [ "$ver" = "$PINNED_ZIG" ]; then
      _prepend_if_dir "$zcand"
      break
    fi
  fi
done

# Companion toolchains (Cargo, Bun, Elan/Lean4, LLVM-MCA, Smithers)
for extra in \
  "$HOME/.local/bin" \
  "$HOME/.cargo/bin" \
  "$HOME/.bun/bin" \
  "$HOME/.elan/bin" \
  "$HOME/.uphill/bin" \
  "$HOME/.local/node/bin" \
  "/opt/homebrew/opt/llvm/bin" \
  "/opt/homebrew/opt/llvm@20/bin" \
  "/opt/homebrew/bin"; do
  _prepend_if_dir "$extra"
done

export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$HOME/.cache/zig}"
if [ -z "${SDKROOT:-}" ] && [ "$(uname -s)" = "Darwin" ] && command -v xcrun >/dev/null 2>&1; then
  SDKROOT="$(xcrun --show-sdk-path 2>/dev/null || true)"
  if [ -n "$SDKROOT" ]; then
    export SDKROOT
  fi
fi

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

if [ "${1:-}" = "--doctor" ] || [ $# -eq 0 ]; then
  zig_path="$(command -v zig 2>/dev/null || echo missing)"
  zig_ver="$(zig version 2>/dev/null || echo missing)"
  smthrs_ver="$(smthrs --version 2>/dev/null || echo missing)"
  mca_path="$(command -v llvm-mca 2>/dev/null || echo missing)"
  objdump_path="$(command -v llvm-objdump 2>/dev/null || command -v objdump 2>/dev/null || echo missing)"
  pmu_status="unknown"
  if [ "$(uname -s)" = "Darwin" ]; then
    if command -v xcrun >/dev/null 2>&1; then
      pmu_status="macos-xctrace-cpu-counters"
    fi
  elif [ -r /proc/sys/kernel/perf_event_paranoid ]; then
    p="$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo '?')"
    pmu_status="linux-perf_event_paranoid=$p"
  fi
  cat <<EOF
{
  "repo": "evmts/guillotine",
  "pinned_zig": "$PINNED_ZIG",
  "zig_path": "$zig_path",
  "zig_version": "$zig_ver",
  "zig_match": $([ "$zig_ver" = "$PINNED_ZIG" ] && echo true || echo false),
  "smthrs_version": "$smthrs_ver",
  "llvm_mca": "$mca_path",
  "objdump": "$objdump_path",
  "pmu_capability": "$pmu_status",
  "arch": "$(uname -m)",
  "os": "$(uname -s)"
}
EOF
  exit 0
fi

if [ "${1:-}" = "--" ]; then
  shift
fi
exec "$@"
