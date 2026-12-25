#!/usr/bin/env bash
# PORT-4251: proved-safe rewrites for straight-line EVM code.
#
#   bash experiments/PORT-4251/run.sh
#
# Needs `lake` from Lean 4.35.0 on PATH and Python 3. Builds offline: no Mathlib, EthLib
# or Zean. Optional, to also run generated rewrites on real engines:
#   GUILLOTINE_LIB=/path/to/libguillotine_ffi.so   (zig build shared -Doptimize=ReleaseFast)
#   NODE_MODULES=/path/to/node_modules             (npm i @ethereumjs/evm@10 @ethereumjs/common@10)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

echo "==> build and kernel-check"
lake build

echo "==> axioms"
axioms="$(lake env lean Audit.lean)"
echo "$axioms"
if [ "$(grep -c 'depends on axioms: \[propext, Classical.choice, Quot.sound\]$' <<<"$axioms")" -ne 6 ]; then
  echo "unexpected axiom footprint" >&2
  exit 1
fi

echo "==> demo: is MUL 32 the same as SHL 5? is DIV 3 the same as SHR 1?"
cert=.lake/build/bin/rewrite-cert
"$cert" check CANCUN 602002 60051b
"$cert" check CANCUN 60039004 60011c || [ $? -eq 1 ]

echo "==> the first answer as a certificate, checked by the Lean kernel"
"$cert" emit CANCUN 602002 60051b | lake env lean --stdin

echo "==> pinned verdicts, and what sampling accepts"
python3 eval/evaluate.py corpus --samples "${SAMPLES:-2000}"

engines=()
if [ -n "${GUILLOTINE_LIB:-}" ]; then engines+=(--lib "$GUILLOTINE_LIB"); fi
if [ -n "${NODE_MODULES:-}" ]; then engines+=(--ethereumjs); fi
if [ "${#engines[@]}" -gt 0 ]; then
  echo "==> generated rewrites on real engines"
  python3 eval/evaluate.py engines --pairs "${PAIRS:-3000}" --seed "${SEED:-4251}" "${engines[@]}"
fi
