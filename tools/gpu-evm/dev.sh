#!/usr/bin/env bash
# Builds and runs one test or tool of the GPU EVM without the repository build.
#
#   dev.sh test|run|build ROOT.zig [SHADER.metal ...] [-- ARGS]
#
# Paths are relative to tools/gpu-evm. Run it from the repository root.
# The shader files become one metallib, available as @embedFile("metallib").
#   GE_CACHE    Zig cache and build output (default .scratch/cache-dev)
#   GE_OPT      Debug, ReleaseSafe (default) or ReleaseFast
#   GE_FILTER   test name filter
#   GE_LINK     extra linker inputs, for example the CPU reference library
set -euo pipefail
here=tools/gpu-evm
[ -f "$here/gpu.zig" ] || { echo "run dev.sh from the repository root" >&2; exit 2; }
[ $# -ge 2 ] || { sed -n '2,12p' "$here/dev.sh"; exit 2; }
mode=$1 root=$2
shift 2
shaders=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do shaders+=("$1"); shift; done
[ $# -eq 0 ] || shift

cache=${GE_CACHE:-.scratch/cache-dev}
out=$cache/ge
mkdir -p "$out"
name=$(echo "${root%.zig}" | tr '/' '-')

stale() { [ ! -f "$1" ] || [ -n "$(find "$here/shaders" "$here/metal" -newer "$1" -type f | head -1)" ]; }
if stale "$out/bridge.o"; then
  clang -c -Wall -Wextra -fobjc-arc -O2 "$here/metal/bridge.m" -o "$out/bridge.o"
fi
airs=()
for shader in ${shaders[@]+"${shaders[@]}"}; do
  air=$out/$(basename "${shader%.metal}").air
  if stale "$air"; then
    xcrun metal -std=metal3.2 -O2 -Wno-unused-function -I "$here/shaders" -c "$here/$shader" -o "$air"
  fi
  airs+=("$air")
done
if [ ${#airs[@]} -gt 0 ]; then
  xcrun metallib "${airs[@]}" -o "$out/$name.metallib"
else
  : > "$out/$name.metallib"
fi

common=(--cache-dir "$cache" -O "${GE_OPT:-ReleaseSafe}" -lc -lobjc -framework Metal -framework Foundation "$out/bridge.o")
# shellcheck disable=SC2206
[ -z "${GE_LINK:-}" ] || common+=(${GE_LINK})
modules=(--dep gpu --dep metallib "-Mroot=$here/$root" --dep metallib "-Mgpu=$here/gpu.zig" "-Mmetallib=$out/$name.metallib")
case $mode in
  test) exec zig test "${common[@]}" ${GE_FILTER:+--test-filter "$GE_FILTER"} "${modules[@]}" ;;
  build) exec zig build-exe "${common[@]}" "-femit-bin=$out/$name" "${modules[@]}" ;;
  run) zig build-exe "${common[@]}" "-femit-bin=$out/$name" "${modules[@]}" && exec "$out/$name" "$@" ;;
  *) echo "unknown mode $mode" >&2; exit 2 ;;
esac
