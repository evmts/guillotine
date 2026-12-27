#!/usr/bin/env bash
# Builds the C and Rust libraries that the evm module needs, and the Zig translations of their headers.
#
#   tools/gpu-evm/ref/native.sh OUT
#
# The inputs and flags are those of lib/voltaire/lib/{blst,c-kzg,build}.zig for an optimized native build.
# Finished outputs are kept, delete OUT to build them again.
set -euo pipefail
[ $# -eq 1 ] || { sed -n '2,7p' "$0"; exit 2; }
[ -f tools/gpu-evm/ref/native.sh ] || { echo "run native.sh from the repository root" >&2; exit 2; }
mkdir -p "$1/native" "$1/gen"
out=$(cd "$1" && pwd)
root=$(pwd)
kzg=lib/voltaire/lib/c-kzg-4844
cache=${GE_CACHE:-.scratch/cache-oracle}
zig=${ZIG:-zig}
cc=(clang -c -O3 -mcpu=native)
if [ "$(uname -s)" = Linux ]; then
  cc=(gcc -fPIC -c -O3 -march=native)
fi

if [ ! -f "$out/native/libblst.a" ]; then
  "${cc[@]}" -std=c99 -I "$kzg/blst/bindings" "$kzg/blst/src/server.c" -o "$out/native/blst.o"
  "${cc[@]}" -I "$kzg/blst/bindings" "$kzg/blst/build/assembly.S" -o "$out/native/blst_asm.o"
  ar rcs "$out/native/libblst.a" "$out/native/blst.o" "$out/native/blst_asm.o"
fi
if [ ! -f "$out/native/libckzg.a" ]; then
  "${cc[@]}" -std=c99 -I "$kzg/src" -I "$kzg/blst/bindings" "$kzg/src/ckzg.c" -o "$out/native/ckzg.o"
  ar rcs "$out/native/libckzg.a" "$out/native/ckzg.o"
fi

translate() { # NAME HEADER [INCLUDE ...]
  local name=$1 header=$2 flags=()
  shift 2
  for include in "$@"; do flags+=(-I "$include"); done
  [ -s "$out/gen/$name.zig" ] && return
  "$zig" translate-c -lc --cache-dir "$cache" ${flags[@]+"${flags[@]}"} "$header" > "$out/gen/$name.zig.new"
  mv "$out/gen/$name.zig.new" "$out/gen/$name.zig"
}
translate ckzg_c "$kzg/src/ckzg.h" "$kzg/src" "$kzg/blst/bindings"
translate blst_c "$kzg/blst/bindings/blst.h"
translate bn254_wrapper_c lib/voltaire/lib/bn254_wrapper.h
translate keccak_wrapper_c lib/voltaire/lib/keccak_wrapper.h

if [ ! -f "$out/native/libcrypto_wrappers.a" ]; then
  (cd lib/voltaire && cargo build --release --locked --offline -j "${GE_REF_JOBS:-3}" --target-dir "$out/rust")
  cp "$out/rust/release/libcrypto_wrappers.a" "$out/native/libcrypto_wrappers.a"
fi
echo "native libraries are in ${out#"$root"/}/native"
