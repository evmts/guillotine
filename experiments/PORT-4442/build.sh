#!/bin/sh
# Builds kzg-jvm.jar from an unmodified c-kzg-4844 source tree that contains blst.
#
#   sh build.sh <c-kzg-4844 directory> <output directory>
#
# Needs clang and wasm-ld (LLVM 18 or later) and a JDK 11 or later. Nothing is downloaded.
set -eu

[ $# -eq 2 ] || { echo "usage: sh build.sh <c-kzg-4844 directory> <output directory>" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
ckzg=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
clang=${CLANG:-clang}
wasm_ld=${WASM_LD:-wasm-ld}
mkdir -p "$out/obj" "$out/tool" "$out/classes/kzg/jvm"

common="--target=wasm32-unknown-unknown -nostdlib -ffreestanding -std=c11 -O2
  -mbulk-memory -msign-ext -mno-multivalue -D__BLST_NO_ASM__ -D__BLST_PORTABLE__
  -I$here/wasm/include -I$ckzg/src -I$ckzg/blst/bindings"

# HotSpot does not compile methods over 8000 bytes of bytecode. These options give blst's generic
# limb loops one copy per operand width, unroll those copies, and keep everything else small.
limbs="-fno-inline-functions -mllvm -inline-threshold=100
  -mllvm -funcspec-for-literal-constant -mllvm -force-specialization
  -mllvm -funcspec-max-clones=8 -mllvm -funcspec-min-function-size=20
  -mllvm -unroll-full-max-count=16 -mllvm -unroll-threshold=2000"

# shellcheck disable=SC2086
"$clang" $common $limbs -c "$ckzg/blst/src/server.c" -o "$out/obj/blst.o"
# shellcheck disable=SC2086
"$clang" $common -mllvm -inline-threshold=50 -c "$ckzg/src/ckzg.c" -o "$out/obj/ckzg.o"
# shellcheck disable=SC2086
"$clang" $common -mllvm -inline-threshold=50 -c "$here/wasm/kzg_module.c" -o "$out/obj/module.o"
# shellcheck disable=SC2086
"$clang" $common -c "$here/wasm/opcodes.c" -o "$out/obj/opcodes.o"
"$wasm_ld" --no-entry --gc-sections --stack-first -z stack-size=1048576 \
  -o "$out/opcodes.wasm" "$out/obj/opcodes.o"
"$wasm_ld" --no-entry --gc-sections --stack-first -z stack-size=1048576 \
  -o "$out/kzg.wasm" "$out/obj/module.o" "$out/obj/ckzg.o" "$out/obj/blst.o"

javac --release 11 -Xlint:all -Werror -d "$out/tool" "$here"/src/build/java/kzg/build/*.java
java -cp "$out/tool" kzg.build.Translate "$out/kzg.wasm" "$out/classes" "$out/obj/initial.mem"
javac --release 11 -Xlint:all -Werror -cp "$out/classes" -d "$out/classes" \
  "$here"/src/main/java/kzg/jvm/*.java
java -cp "$out/classes" kzg.jvm.ImageBuilder "$out/obj/initial.mem" 1048576 \
  "$ckzg/src/trusted_setup.txt" "$out/classes/kzg/jvm/kzg.img"
jar --create --file "$out/kzg-jvm.jar" -C "$out/classes" kzg
ls -l "$out/kzg-jvm.jar"
