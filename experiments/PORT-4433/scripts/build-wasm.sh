#!/usr/bin/env bash
# Build guillotine.wasm from this checkout.
#
#   ZIG=/path/to/zig scripts/build-wasm.sh <new-output-dir> [zig build options...]
#
# Needs Zig 0.17.1 (`pip install ziglang==0.17.1` works), Node.js 20+, and cargo with the
# wasm32-unknown-unknown target (Keccak comes from a Rust crate).
# STAGE_SKIP=kzg,bls-signature,bls12-381 builds the negative control.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?pass a new output directory}
shift
mkdir -p "$out"
out=$(cd "$out" && pwd)
node "$here/scripts/stage.mjs" "$out/stage" ${STAGE_SKIP:+"--skip=$STAGE_SKIP"}
cp "$here"/zig/build.zig "$here"/zig/build.zig.zon "$here"/zig/portable.zig "$out/"
# Zig looks for vendored packages beside the root build.zig; without this it would download them.
cp -r "$out/stage/guillotine/zig-pkg" "$out/zig-pkg"
cd "$out"
"${ZIG:-zig}" build -j2 "$@"
ls -l zig-out/bin/guillotine.wasm
