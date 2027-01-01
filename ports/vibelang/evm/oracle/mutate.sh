#!/bin/bash
# Mutation check of the differential harness: every planted bug must be caught.
# usage: mutate.sh <compiler> <oracle> <scratch dir> <case file>...
# With NATIVE set to a cargo target directory that native/build.sh has filled,
# the mutants are built for the native target.
# Give the cheap cases first; four mutations are checked at a time.
set -u
export here=$(cd "$(dirname "$0")/.." && pwd) tsc=$1 oracle=$2 scratch=$3
shift 3
export cases="$*"
rm -rf "$scratch/m"; mkdir -p "$scratch/m"
for c in $cases; do
  # Cases the Zig engine cannot run carry their expected output, checked otherwise.
  if [ -f "${c%.case}.want" ]; then cp "${c%.case}.want" "$scratch/m/$(basename "$c").want"; continue; fi
  "$oracle" run "$c" > "$scratch/m/$(basename "$c").want" & done; wait
one() {
  line=$(sed -n "$1p" "$here/oracle/mutations.txt")
  file=${line%%@@*}; rest=${line#*@@}; from=${rest%%@@*}; to=${rest#*@@}
  d="$scratch/m/$1"; mkdir -p "$d"; cp "$here"/*.vibe "$here"/*.ts "$here/package.json" "$d"; ln -s "$here/node_modules" "$d/node_modules"
  if ! grep -qF -- "$from" "$d/$file"; then echo "STALE  $file: $from"; return; fi
  F="$from" T="$to" perl -0pi -e 's/\Q$ENV{F}\E/$ENV{T}/' "$d/$file"
  flags=""
  if [ -n "${NATIVE:-}" ]; then
    cp "$here/native/backend.vibe" "$d/backend.vibe"
    export VIBE_FFI_LIBRARY_PATH=$NATIVE/release
    flags="--target=native --preview-native"
  fi
  if ! "$tsc" aot "$d/engine.vibe" $flags -o "$d/engine" > "$d/log" 2>&1; then echo "BUILD  $file: $from"; return; fi
  caught=""
  for c in $cases; do
    timeout 60 "$d/engine" run "$c" 2>&1 | cmp -s - "$scratch/m/$(basename "$c").want" || { caught=$(basename "$c"); break; }
  done
  rm -f "$d/engine"
  if [ -z "$caught" ] && "$tsc" aot "$d/tests.vibe" $flags -o "$d/tests" >> "$d/log" 2>&1; then
    timeout 60 "$d/tests" > /dev/null 2>&1 || caught="unit tests"
    rm -f "$d/tests"
  fi
  if [ -z "$caught" ]; then echo "MISSED $file: $from -> $to"; else echo "caught $file: $from -> $to ($caught)"; fi
}
export -f one
seq "$(wc -l < "$here/oracle/mutations.txt")" | xargs -P4 -I{} bash -c 'one {}' | sort | tee "$scratch/m/report"
bad=$(grep -vc '^caught' "$scratch/m/report")
echo "$(wc -l < "$scratch/m/report") mutations, $bad not caught"
[ "$bad" = 0 ]
