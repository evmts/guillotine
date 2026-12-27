#!/usr/bin/env bash
# Local pre-push checks. The AST pass scans the paths listed below and skips
# engines and build artifacts. CI checks every tracked Zig file, then runs
# additional jobs including Smithers factory and agent evaluation tests.
# Usage: scripts/check-fast.sh   (or `zig build check`)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if ! command -v zig >/dev/null 2>&1; then
  for cand in "$HOME/.zvm/0.17.1" "$HOME/.zvm/bin"; do
    if [ -x "$cand/zig" ]; then
      export PATH="$cand:$PATH"
      break
    fi
  done
fi

echo "==> [1/10] zig ast-check (src/, test/, bench/, verify/, build.zig)"
jobs="$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)"
files_tmp="$(mktemp)"
trap 'rm -f "$files_tmp"' EXIT
find build.zig src test bench verify -name '*.zig' \
  -not -path '*/.zig-cache/*' -not -path '*/zig-out/*' -not -path '*/zig-pkg/*' \
  -not -path '*/engines/*' -print0 > "$files_tmp"
checked="$(tr -cd '\0' < "$files_tmp" | wc -c | tr -d ' ')"
test "$checked" -gt 0
xargs -0 -P "$jobs" -n 1 zig ast-check < "$files_tmp"
echo "    zig ast-check: $checked files OK"

echo "==> [2/10] zig fmt --check src/ build.zig bench/"
zig fmt --check src/ build.zig bench/

echo "==> [3/10] TigerStyle safety & opcode-handler hook linter"
python3 scripts/check-tigerstyle.py --stats
python3 -m unittest scripts/test_check_tigerstyle.py

echo "==> [4/10] Unit test inventory (+ self-test)"
python3 scripts/check-unit-test-inventory.py --self-test
python3 scripts/check-unit-test-inventory.py

echo "==> [5/10] Test tree orphan inventory (+ unit tests)"
python3 scripts/check-test-inventory.py --stats
python3 -m unittest scripts/test_check_test_inventory.py

echo "==> [6/10] Memory safety audit registry (+ self-test & unit tests)"
python3 scripts/check-memory-audit.py --self-test
python3 -m unittest scripts/test_check_memory_audit.py
python3 scripts/check-memory-audit.py --stats

echo "==> [7/10] C ABI parity and FFI fuzz campaign partition"
python3 scripts/check-c-abi-parity.py --stats
python3 -m unittest scripts/test_check_c_abi_parity.py
python3 -m unittest scripts/test_ffi_partition.py

echo "==> [8/10] Lean 4 proof hygiene (+ unit tests)"
python3 scripts/check-lean-hygiene.py --stats
python3 -m unittest scripts/test_check_lean_hygiene.py

echo "==> [9/10] SMT model_pins.json & opcode table audit (solver-free)"
python3 verify/smt/run_smt_suite.py --check-pins

echo "==> [10/10] Deterministic review gates (+ negative-proof unit tests)"
python3 scripts/check-review-gates.py --stats
python3 -m unittest scripts/test_check_review_gates.py

echo "ALL FAST CHECKS PASSED."
