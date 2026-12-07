#!/usr/bin/env bash
# Builds the cleverEVM runners from pinned revisions (bench/compare/versions.json):
#   bench/compare/bin/compare-clever      interpreter, any host with clang
#   bench/compare/bin/compare-clever-jit  ARM64 Tier-2 JIT, Apple Silicon macOS only
#
# The interpreter links clever-evm's committed drop-in C (dist/clever_evm.c). The JIT also
# needs the ARM64 compiler emitted by the pinned CleverLang compiler (a Lean 4 program,
# built here with elan/lake, or taken from $CLEVER_BIN). Run from anywhere.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CACHE="$ROOT/.cache"
BIN_DIR="$ROOT/bin"
OUT="$CACHE/clever-build"
CLEVER_EVM_REV=01615f27a8bd4e5dd1cd3107f6623886f1e5c8c1
CLEVERLANG_REV=a28cb5ee
CC="${CC:-clang}"
mkdir -p "$BIN_DIR" "$OUT"

checkout() { # url dir rev
  if [ ! -d "$2/.git" ]; then
    git clone --quiet "$1" "$2"
  fi
  if ! git -C "$2" cat-file -e "$3^{commit}" 2>/dev/null; then
    git -C "$2" fetch --quiet origin
  fi
  git -C "$2" checkout --quiet --detach "$3"
}

checkout https://github.com/cleverlang/clever-evm "$CACHE/clever-evm" "$CLEVER_EVM_REV"
SRC="$CACHE/clever-evm"

echo "==> cleverEVM interpreter (clever-evm@${CLEVER_EVM_REV:0:12})"
"$CC" -std=c11 -O3 -mcpu=native -c "$SRC/dist/clever_evm.c" -o "$OUT/clever_evm.o"
"$CC" -std=c11 -O3 -mcpu=native -Wall -Wextra -Werror -I"$SRC/dist" \
  "$HERE/main.c" "$OUT/clever_evm.o" -o "$BIN_DIR/compare-clever"

if [ "$(uname -s)/$(uname -m)" != "Darwin/arm64" ]; then
  echo "==> cleverEVM JIT skipped: Apple Silicon macOS only"
  exit 0
fi

echo "==> cleverEVM ARM64 JIT (CleverLang@${CLEVERLANG_REV})"
clever_bin="${CLEVER_BIN:-}"
if [ -z "$clever_bin" ]; then
  checkout https://github.com/cleverlang/cleverlang "$CACHE/cleverlang" "$CLEVERLANG_REV"
  (cd "$CACHE/cleverlang" && PATH="$HOME/.elan/bin:$PATH" lake build clever)
  clever_bin="$CACHE/cleverlang/.lake/build/bin/clever"
fi
[ -x "$clever_bin" ] || { echo "build: no CleverLang compiler at $clever_bin" >&2; exit 2; }

# The JIT compiler is its own CleverLang entry (src/jit/jit_arm64.clvr); the interpreter C
# is dist/clever_evm.c (the same `clever c src/api.clvr --require-noabort` output) with the
# native dispatch spliced in by clever-evm's jit/integrate.py.
(cd "$SRC" && CLEVER_TV=strict "$clever_bin" c src/jit/jit_arm64.clvr --require-noabort -o "$OUT/jit_arm64.c" >/dev/null)
(cd "$SRC" && "$clever_bin" header src/jit/jit_arm64.clvr -o "$OUT/jit_arm64.h")
python3 -I "$SRC/jit/integrate.py" "$SRC/dist/clever_evm.c" "$OUT/clever_evm_jit.c"
flags=(-std=c11 -O3 -mcpu=native -DCLEVER_EVM_JIT -I"$SRC/dist" -I"$OUT" -I"$SRC/jit")
"$CC" "${flags[@]}" -c "$OUT/clever_evm_jit.c" -o "$OUT/clever_evm_jit.o"
"$CC" "${flags[@]}" -c "$OUT/jit_arm64.c" -o "$OUT/jit_arm64.o"
"$CC" "${flags[@]}" -Wall -Wextra -Werror -c "$SRC/jit/jit_host.c" -o "$OUT/jit_host.o"
# Route native compilations through the runner's counter (jit_compiled / compile_ns).
"$CC" "${flags[@]}" -Wall -Wextra -Werror -Dclever_jit_image_build=compare_clever_jit_image_build \
  -c "$SRC/jit/jit_cache.c" -o "$OUT/jit_cache.o"
"$CC" "${flags[@]}" -Wall -Wextra -Werror "$HERE/main.c" \
  "$OUT/clever_evm_jit.o" "$OUT/jit_arm64.o" "$OUT/jit_host.o" "$OUT/jit_cache.o" \
  -o "$BIN_DIR/compare-clever-jit"
echo "==> cleverEVM runners built in $BIN_DIR"
