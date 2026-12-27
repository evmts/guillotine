#!/usr/bin/env bash
# Run the serial Guillotine vs revm suite without a GPU or Metal SDK.
set -euo pipefail
here=tools/gpu-evm
export GE_REF_OUT=${GE_REF_OUT:-.scratch/ref}
export GE_CACHE=${GE_CACHE:-.scratch/cache-oracle}
mkdir -p "$GE_REF_OUT"
GE_REF_OUT=$(cd "$GE_REF_OUT" && pwd)
"$here/ref/build.sh" serial-cancun serial-prague serial-osaka revm
case $(uname -s) in
  Darwin) ext=dylib ;;
  Linux) ext=so; export LD_LIBRARY_PATH="$GE_REF_OUT${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ;;
esac
export GE_REF_KINDS=serial,revm GE_REF_REVM="$GE_REF_OUT/gpu-evm-revm"
"${ZIG:-zig}" test -lc --cache-dir "$GE_CACHE" -O "${GE_OPT:-Debug}" \
  "$GE_REF_OUT/libguillotine_ref.$ext" --dep gpu "-Mroot=$here/tests/ref.zig" "-Mgpu=$here/gpu.zig" \
  --test-no-exec "-femit-bin=$GE_REF_OUT/ref-tests"
exec "$GE_REF_OUT/ref-tests"
