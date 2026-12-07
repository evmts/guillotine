#!/usr/bin/env bash
# Explicit build-graph inputs only: never search caches for potentially stale archives.
set -euo pipefail
output=${1:?output archive}
shift
if [ "$#" -lt 4 ]; then
  echo "expected core, blst, c-kzg, and Rust crypto archives" >&2
  exit 1
fi
for archive in "$@"; do test -s "$archive"; done
mkdir -p "$(dirname "$output")"
case "$(uname -s)" in
  Darwin) /usr/bin/libtool -static -o "$output" "$@" ;;
  Linux)
    # MRI paths are quoted so checkout/cache paths containing spaces work.
    {
      printf 'CREATE "%s"\n' "$output"
      for archive in "$@"; do printf 'ADDLIB "%s"\n' "$archive"; done
      printf 'SAVE\nEND\n'
    } | ar -M
    ;;
  *) echo "bundle-static requires macOS libtool or Linux GNU ar" >&2; exit 1 ;;
esac
