#!/usr/bin/env bash
# Builds and runs one test or tool of the GPU EVM without the repository build.
#
#   dev.sh test|run|build ROOT.zig [SHADER.metal ...] [-- ARGS]
#
# Paths are relative to tools/gpu-evm. Run it from the repository root.
# The shader files become one metallib, available as @embedFile("metallib").
#   GE_CACHE    Zig cache and build output (default .scratch/cache-dev)
#   GE_OPT      Debug (compiles fastest), ReleaseSafe (default) or ReleaseFast
#   GE_FILTER   test name filter
#   GE_LINK     extra linker inputs, for example the CPU reference library
#   GE_RUN      command that starts the finished program, for example a debugger or a lock
set -euo pipefail
here=tools/gpu-evm
[ -f "$here/gpu.zig" ] || { echo "run dev.sh from the repository root" >&2; exit 2; }
[ $# -ge 2 ] || { sed -n '2,13p' "$here/dev.sh"; exit 2; }
mode=$1 root=$2 zig=${ZIG:-zig}
shift 2
shaders=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do shaders+=("$1"); shift; done
[ $# -eq 0 ] || shift

cache=${GE_CACHE:-.scratch/cache-dev}
out=$cache/ge
mkdir -p "$out"
name=$(echo "${root%.zig}" | tr '/' '-')

# True when the output is missing or older than a file that it was made from.
stale() {
  [ -f "$1" ] && [ -f "$1.d" ] || return 0
  local input
  for input in $(sed -e 's/^[^:]*://' -e 's/\\$//' "$1.d"); do
    [ -e "$input" ] && [ ! "$input" -nt "$1" ] || return 0
  done
  return 1
}
# compile OUTPUT COMMAND...: the command writes the output and the list of its inputs.
compile() {
  local output=$1
  shift
  "$@" -MMD -MF "$output.d.new" -o "$output.new" && mv "$output.d.new" "$output.d" && mv "$output.new" "$output"
}
jobs=()
if stale "$out/bridge.o"; then
  compile "$out/bridge.o" clang -c -Wall -Wextra -fobjc-arc -O2 "$here/metal/bridge.m" &
  jobs+=($!)
fi
airs=()
for shader in ${shaders[@]+"${shaders[@]}"}; do
  air=$out/$(basename "${shader%.metal}").air
  if stale "$air"; then
    compile "$air" xcrun metal -std=metal3.2 -O2 -Wno-unused-function -I "$here/shaders" -c "$here/$shader" &
    jobs+=($!)
  fi
  airs+=("$air")
done
for job in ${jobs[@]+"${jobs[@]}"}; do wait "$job"; done
if [ ${#airs[@]} -gt 0 ]; then
  xcrun metallib "${airs[@]}" -o "$out/$name.metallib"
else
  : > "$out/$name.metallib"
fi

# shellcheck disable=SC2206
start=(${GE_RUN:-})
#LOCAL several people share this machine: functional runs share the GPU, GE_LOCK=exclusive has it alone
[ ${#start[@]} -gt 0 ] || [ ! -f .scratch/gpulock.py ] || start=(python3 .scratch/gpulock.py "${GE_LOCK:-shared}" --) #LOCAL
starter=()
for word in ${start[@]+"${start[@]}"}; do starter+=(--test-cmd "$word"); done
[ ${#starter[@]} -eq 0 ] || starter+=(--test-cmd-bin)

common=(--cache-dir "$cache" -O "${GE_OPT:-ReleaseSafe}" -lc -lobjc -framework Metal -framework Foundation "$out/bridge.o")
# shellcheck disable=SC2206
[ -z "${GE_LINK:-}" ] || common+=(${GE_LINK})
modules=(--dep gpu --dep metallib "-Mroot=$here/$root" --dep metallib "-Mgpu=$here/gpu.zig" "-Mmetallib=$out/$name.metallib")
case $mode in
  test) exec "$zig" test "${common[@]}" ${GE_FILTER:+--test-filter "$GE_FILTER"} ${starter[@]+"${starter[@]}"} "${modules[@]}" ;;
  build) exec "$zig" build-exe "${common[@]}" "-femit-bin=$out/$name" "${modules[@]}" ;;
  run) "$zig" build-exe "${common[@]}" "-femit-bin=$out/$name" "${modules[@]}" && exec ${start[@]+"${start[@]}"} "$out/$name" "$@" ;;
  *) echo "unknown mode $mode" >&2; exit 2 ;;
esac
