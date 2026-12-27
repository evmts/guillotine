#!/usr/bin/env bash
# Run from any directory. All deliberately invalid inputs live in a scratch tree.
set -euo pipefail
cd "$(dirname "$0")"
lake build
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cp -R .lake/build/lib/lean/GpuEvm "$scratch/"
cat > "$scratch/GpuEvm/Probe.lean" <<'LEAN'
-- This private declaration is unused and deliberately outside the GpuEvm namespace.
private axiom unapprovedGPUAssumption : False
LEAN
lake env lean -R "$scratch" -o "$scratch/GpuEvm/Probe.olean" "$scratch/GpuEvm/Probe.lean"
cat > "$scratch/Test.lean" <<'LEAN'
import GpuEvm.Audit
import GpuEvm.Probe

#gpu_axiom_audit
LEAN
if lake env sh -c 'LEAN_PATH="$1:$LEAN_PATH" lean "$1/Test.lean"' _ "$scratch" >"$scratch/output" 2>&1; then
    echo 'GPU audit accepted an unapproved assumption' >&2
    exit 1
fi
if ! grep -q 'forbidden axiom uses' "$scratch/output" || ! grep -q 'unapprovedGPUAssumption' "$scratch/output"; then
    cat "$scratch/output" >&2
    exit 1
fi
echo 'GPU audit rejected the private assumption in the test module'
