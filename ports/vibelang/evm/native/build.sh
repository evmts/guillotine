#!/bin/bash
# Builds the engine for the native target: VibeLang -> C -> machine code.
# usage: build.sh <compiler> <out file> [scratch dir] [entry file]
# The sources are those of the Bun target; only backend.vibe is replaced. The
# emitted C is kept beside the output as <out file>.c.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd) tsc=$1 out=$2 scratch=${3:-$(mktemp -d)} entry=${4:-engine.vibe}
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$scratch/cargo}
cargo build --release --locked --quiet --manifest-path "$here/native/Cargo.toml"
stage=$scratch/stage
mkdir -p "$stage"
cp "$here"/*.vibe "$stage"
cp "$here/native/backend.vibe" "$stage/backend.vibe"
export VIBE_FFI_LIBRARY_PATH=$CARGO_TARGET_DIR/release
"$tsc" aot "$stage/$entry" --target=native --preview-native --emit-only -o "$out.c"
"$tsc" aot "$stage/$entry" --target=native --preview-native -o "$out"
