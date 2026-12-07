#!/usr/bin/env bash
# Link the real C ABI suite using only the shipped bundle and system libraries.
set -euo pipefail
output=$(mktemp -d)
trap 'rm -rf "$output"' EXIT
system=(-pthread)
if [ "$(uname -s)" = Linux ]; then system=(-pthread -lunwind -ldl -lm); fi
for suite in basic v2 v4 safety; do
  cc -std=c99 -Isdks/c/include "sdks/c/tests/${suite}_test.c" \
    zig-out/lib/libguillotine_ffi_bundle.a "${system[@]}" -o "$output/$suite"
  "$output/$suite"
done
